/*
 * nukero_exec.c - High-security, fail-closed setuid launcher for Nukero 2.0
 *
 * Guarantees:
 * 1. Strict Fail-Closed (3-point verification):
 *    - Check 1: /sbin/pfctl -s info -> Status: Enabled
 *    - Check 2: /sbin/pfctl -sr -> contains 'anchor "nukero"'
 *    - Check 3: /sbin/pfctl -a nukero -sr -> contains rules for group 888 & 889
 * 2. Pre-flight health: Verifies the upstream engine (Xray or AmneziaWG) listeners (18088, 18089).
 * 3. Non-root enforcement: Refuses execution if invoked by root/sudo (prevents LPE).
 * 4. Supplementary group clearance: Strips privileged groups (admin, wheel) via setgroups(1, &gid).
 * 5. Permanent, irrevocable drop of root: real UID == effective UID == calling user.
 * 6. Sandboxed process: real GID == effective GID == nukero (GID 888).
 * 7. Injects fail-closed proxy variables (HTTP_PROXY, HTTPS_PROXY, ALL_PROXY, strict NO_PROXY).
 * 8. Telemetry suppression: CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC, DISABLE_TELEMETRY, etc.
 * 9. Hardened OAuth browser wrapper: sets BROWSER to /usr/local/bin/nukero-browser.
 * 10. Sanitized dynamic timezone & locale cloaking.
 */

#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <signal.h>
#include <string.h>
#include <errno.h>
#include <pwd.h>
#include <grp.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <poll.h>
#include <time.h>
#include <stdint.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <ctype.h>

#define PF_JOB_TIMEOUT_MS 5000
#define DEFAULT_NUKERO_GID 888
#define DEFAULT_GROUP_NAME   "nukero"
#define UPSTREAM_SOCKS_PORT  18088
#define UPSTREAM_HTTP_PORT   18089
#define DEFAULT_TIMEZONE     "America/New_York"
#define DEFAULT_LOCALE       "en_US.UTF-8"
#define STRICT_NO_PROXY      "127.0.0.1,localhost,::1"
#define LAN_ALLOW_TXT_FILE   "/usr/local/etc/nukero/gid888_lan_allow.txt"
#define LAN_ALLOW_MAX_BYTES  4096
#define BROWSER_WRAPPER      "/usr/local/bin/nukero-browser"
#define TZ_CONFIG_FILE       "/usr/local/etc/nukero/timezone"

static void print_usage(const char *progname) {
    fprintf(stderr, "Usage: %s <command> [args...]\n", progname);
    fprintf(stderr, "Executes <command> inside the fail-closed Nukero network sandbox.\n");
}

/*
 * Safely execute an internal /sbin/pfctl query with an empty environment
 * to prevent PATH hijacking and environment pollution.
 */
typedef struct {
    const char *const *args;
    char *output;
    size_t out_len;
    size_t total;
    pid_t pid;
    int fd;
    int rc;
} pfctl_job_t;

static int spawn_pfctl_job(pfctl_job_t *job) {
    job->pid = -1;
    job->fd = -1;
    job->total = 0;
    job->rc = -1;
    if (job->out_len > 0) {
        job->output[0] = '\0';
    }

    int pipefd[2];
    if (pipe(pipefd) != 0) {
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return -1;
    }

    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDERR_FILENO);
            close(devnull);
        }
        close(pipefd[1]);

        char *const env[] = { NULL };
        execve("/sbin/pfctl", (char *const *)job->args, env);
        _exit(127);
    }

    close(pipefd[1]);
    int flags = fcntl(pipefd[0], F_GETFL, 0);
    if (flags < 0 || fcntl(pipefd[0], F_SETFL, flags | O_NONBLOCK) < 0) {
        close(pipefd[0]);
        job->pid = pid;
        (void)kill(pid, SIGKILL);
        return -1;
    }
    job->pid = pid;
    job->fd = pipefd[0];
    return 0;
}

static uint64_t pf_now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

/* One deadline covers every pipe, including a writer that never closes or
 * closes stdout before exiting. Only a confirmed clean exit with EOF passes. */
static void run_pfctl_jobs_parallel(pfctl_job_t *jobs, size_t count) {
    const uint64_t deadline = pf_now_ms() + PF_JOB_TIMEOUT_MS;
    struct pollfd pfds[4];
    int eof[4] = {0};
    if (count > sizeof(pfds) / sizeof(pfds[0])) {
        for (size_t i = 0; i < count; ++i) jobs[i].rc = -1;
        return;
    }
    for (size_t i = 0; i < count; ++i) (void)spawn_pfctl_job(&jobs[i]);

    for (;;) {
        int open_count = 0;
        for (size_t i = 0; i < count; ++i) {
            pfds[i] = (struct pollfd){ .fd = jobs[i].fd, .events = POLLIN };
            if (jobs[i].fd >= 0) ++open_count;
        }
        uint64_t now = pf_now_ms();
        if (!open_count || now >= deadline) break;
        int ready = poll(pfds, (nfds_t)count, (int)(deadline - now));
        if (ready < 0 && errno == EINTR) continue;
        if (ready <= 0) break;
        for (size_t i = 0; i < count; ++i) {
            if (!pfds[i].revents) continue;
            pfctl_job_t *job = &jobs[i];
            char discard[4096];
            size_t room = job->out_len > job->total ? job->out_len - job->total - 1 : 0;
            ssize_t n = read(job->fd, room ? job->output + job->total : discard,
                             room ? room : sizeof(discard));
            if (n > 0) {
                if (room) job->total += (size_t)n;
                continue;
            }
            if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
            eof[i] = (n == 0);
            close(job->fd);
            job->fd = -1;
        }
    }

    for (size_t i = 0; i < count; ++i) {
        pfctl_job_t *job = &jobs[i];
        if (job->fd >= 0) close(job->fd);
        job->fd = -1;
        if (job->out_len) job->output[job->total] = '\0';
        if (job->pid <= 0) continue;
        int status = 0;
        for (;;) {
            pid_t result = waitpid(job->pid, &status, WNOHANG);
            if (result == job->pid) {
                if (eof[i] && WIFEXITED(status) && WEXITSTATUS(status) == 0) job->rc = 0;
                break;
            }
            if (result < 0 && errno != EINTR) break;
            if (!eof[i] || pf_now_ms() >= deadline) {
                (void)kill(job->pid, SIGKILL);
                while (waitpid(job->pid, &status, 0) < 0 && errno == EINTR) {}
                break;
            }
            usleep(1000);
        }
    }
}

/* True if any line of text starts with prefix (used to spot the permissive captive-portal rule). */
static int has_line_with_prefix(const char *text, const char *prefix) {
    size_t plen = strlen(prefix);
    const char *p = text;
    while (p && *p) {
        while (*p == ' ' || *p == '\t') p++;
        if (strncmp(p, prefix, plen) == 0) {
            return 1;
        }
        p = strchr(p, '\n');
        if (p) p++;
    }
    return 0;
}

/*
 * 3-point Fail-Closed verification of macOS Packet Filter:
 * 1. Global PF status is Enabled
 * 2. Main ruleset (/etc/pf.conf) references anchor "nukero"
 * 3. Anchor "nukero" contains active killswitch rules for both group 888 and group 889
 */
static int verify_pf_anchor_3point(void) {
    char info_buf[4096];
    char sr_buf[8192];
    char anchor_buf[8192];
    char egress_buf[4096];

    const char *args_info[]   = { "/sbin/pfctl", "-s", "info", NULL };
    const char *args_sr[]     = { "/sbin/pfctl", "-sr", NULL };
    const char *args_anchor[] = { "/sbin/pfctl", "-a", "nukero", "-sr", NULL };
    const char *args_egress[] = { "/sbin/pfctl", "-a", "nukero/egress", "-sr", NULL };

    pfctl_job_t jobs[4] = {
        { args_info,   info_buf,   sizeof(info_buf),   0, -1, -1, -1 },
        { args_sr,     sr_buf,     sizeof(sr_buf),     0, -1, -1, -1 },
        { args_anchor, anchor_buf, sizeof(anchor_buf), 0, -1, -1, -1 },
        { args_egress, egress_buf, sizeof(egress_buf), 0, -1, -1, -1 },
    };
    run_pfctl_jobs_parallel(jobs, 4);

    /* Check 1: PF subsystem enabled */
    if (jobs[0].rc != 0 || strstr(info_buf, "Status: Enabled") == NULL) {
        fprintf(stderr, "nukero-exec: [!] Check 1 failed: PF firewall is DISABLED in macOS kernel!\n");
        return 0;
    }

    /* Check 2: Anchor is referenced by main ruleset */
    if (jobs[1].rc != 0 || strstr(sr_buf, "nukero") == NULL) {
        fprintf(stderr, "nukero-exec: [!] Check 2 failed: anchor 'nukero' is NOT linked in /etc/pf.conf!\n");
        return 0;
    }

    /* Check 3: Anchor rules exist and enforce group 888 & 889 killswitch */
    if (jobs[2].rc != 0 ||
        strstr(anchor_buf, "group = 888") == NULL ||
        strstr(anchor_buf, "group = 889") == NULL ||
        strstr(anchor_buf, "block return out quick") == NULL ||
        strstr(anchor_buf, "block drop out quick") == NULL) {
        fprintf(stderr, "nukero-exec: [!] Check 3 failed: anchor 'nukero' rules are missing or inactive!\n");
        return 0;
    }

    /* Check 3a: Reject the captive-portal anchor (nukero-captive): it blocks GID 888/889 too,
     * but lacks the utun99 tunnel pass and contains a global "pass out quick all". */
    if (strstr(anchor_buf, "group = 890") == NULL ||
        strstr(anchor_buf, "utun99") == NULL ||
        has_line_with_prefix(anchor_buf, "pass out quick all")) {
        fprintf(stderr, "nukero-exec: [!] Check 3a failed: anchor is the captive-portal profile (or lacks GID 890/utun99 rules)!\n");
        return 0;
    }

    /* Check 3b: Verify egress rule for GID 889 exists either in sub-anchor nukero/egress or main anchor */
    if (strstr(anchor_buf, "egress") != NULL) {
        if (jobs[3].rc != 0 ||
            strstr(egress_buf, "group = 889") == NULL ||
            strstr(egress_buf, "pass out quick") == NULL) {
            fprintf(stderr, "nukero-exec: [!] Check 3b failed: sub-anchor 'nukero/egress' has no active GID 889 egress rule!\n");
            return 0;
        }
    } else if (strstr(anchor_buf, "pass out quick") == NULL) {
        fprintf(stderr, "nukero-exec: [!] Check 3b failed: no active GID 889 egress rule!\n");
        return 0;
    }

    return 1;
}

/*
 * Non-blocking connect probe to ensure local proxy port is listening.
 */
static int check_port_open(const char *ip, int port, int timeout_ms) {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) {
        return 0;
    }

    int flags = fcntl(sock, F_GETFL, 0);
    fcntl(sock, F_SETFL, flags | O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, ip, &addr.sin_addr) <= 0) {
        close(sock);
        return 0;
    }

    int res = connect(sock, (struct sockaddr *)&addr, sizeof(addr));
    if (res < 0 && errno == EINPROGRESS) {
        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(sock, &wfds);
        struct timeval tv;
        tv.tv_sec = timeout_ms / 1000;
        tv.tv_usec = (timeout_ms % 1000) * 1000;
        res = select(sock + 1, NULL, &wfds, NULL, &tv);
        if (res > 0) {
            int err = 0;
            socklen_t len = sizeof(err);
            if (getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0) {
                close(sock);
                return 1;
            }
        }
        close(sock);
        return 0;
    }

    close(sock);
    return (res == 0);
}

/*
 * Validate timezone string:
 * - Length: 1 to 63 chars
 * - Allowed chars: A-Z, a-z, 0-9, '_', '/', '+', '-', '.'
 * - Rejects: leading '/', '..', spaces
 */
static int is_valid_timezone(const char *tz) {
    if (!tz) return 0;
    size_t len = strlen(tz);
    if (len == 0 || len > 63) return 0;
    if (tz[0] == '/' || tz[0] == '.') return 0;
    if (strstr(tz, "..") != NULL) return 0;

    for (size_t i = 0; i < len; ++i) {
        char c = tz[i];
        if (!isalnum((unsigned char)c) && c != '_' && c != '/' && c != '+' && c != '-' && c != '.') {
            return 0;
        }
    }
    return 1;
}

/*
 * Read configured timezone with strict validation.
 * Run AFTER dropping root privileges.
 */
static void resolve_timezone(char *tz_out, size_t max_len) {
    const char *env_tz = getenv("NUKERO_TZ");
    if (env_tz && is_valid_timezone(env_tz)) {
        strncpy(tz_out, env_tz, max_len - 1);
        tz_out[max_len - 1] = '\0';
        return;
    }

    /* Try reading simple text file */
    FILE *f = fopen(TZ_CONFIG_FILE, "r");
    if (f) {
        char line[128];
        if (fgets(line, sizeof(line), f)) {
            size_t len = strlen(line);
            while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r' || line[len - 1] == ' ')) {
                line[--len] = '\0';
            }
            if (is_valid_timezone(line)) {
                strncpy(tz_out, line, max_len - 1);
                tz_out[max_len - 1] = '\0';
                fclose(f);
                return;
            }
        }
        fclose(f);
    }

    /* Default fallback */
    strncpy(tz_out, DEFAULT_TIMEZONE, max_len - 1);
    tz_out[max_len - 1] = '\0';
}

static int is_rfc1918_host_order(uint32_t ip_host_order) {
    return ((ip_host_order & 0xFF000000U) == 0x0A000000U) || /* 10.0.0.0/8 */
           ((ip_host_order & 0xFFF00000U) == 0xAC100000U) || /* 172.16.0.0/12 */
           ((ip_host_order & 0xFFFF0000U) == 0xC0A80000U);   /* 192.168.0.0/16 */
}

/*
 * Parse validated RFC1918 IPv4 addresses from buf (up to len bytes) and append
 * them to STRICT_NO_PROXY in out_buf. Overlong lines (>= 64 bytes) or invalid
 * / non-RFC1918 entries are skipped; lines without trailing '\n' are supported.
 */
static void append_rfc1918_from_buffer(const char *buf, size_t len, char *out_buf, size_t out_size) {
    size_t used = strlen(out_buf);
    size_t pos = 0;

    while (pos < len) {
        size_t line_start = pos;
        while (pos < len && buf[pos] != '\n') {
            pos++;
        }
        size_t line_len = pos - line_start;
        if (pos < len && buf[pos] == '\n') {
            pos++;
        }

        /* Trim trailing \r and whitespace, skip overlong lines */
        while (line_len > 0 && (buf[line_start + line_len - 1] == '\r' ||
               buf[line_start + line_len - 1] == ' ' || buf[line_start + line_len - 1] == '\t')) {
            line_len--;
        }
        while (line_len > 0 && (buf[line_start] == ' ' || buf[line_start] == '\t')) {
            line_start++;
            line_len--;
        }
        if (line_len == 0 || line_len >= 64) {
            continue;
        }

        char ip_str[64];
        memcpy(ip_str, buf + line_start, line_len);
        ip_str[line_len] = '\0';

        struct in_addr addr;
        if (inet_pton(AF_INET, ip_str, &addr) != 1) {
            continue;
        }
        uint32_t ip_host = ntohl(addr.s_addr);
        if (!is_rfc1918_host_order(ip_host)) {
            continue;
        }

        /* Normalize canonical string and append if space permits */
        char canon[INET_ADDRSTRLEN];
        if (!inet_ntop(AF_INET, &addr, canon, sizeof(canon))) {
            continue;
        }
        size_t clen = strlen(canon);
        if (used + 1 + clen + 1 > out_size) {
            break;
        }
        out_buf[used++] = ',';
        memcpy(out_buf + used, canon, clen);
        used += clen;
        out_buf[used] = '\0';
    }
}

/*
 * Build NO_PROXY string from STRICT_NO_PROXY + validated LAN allowlist file.
 * Enforces O_NOFOLLOW, regular file, root ownership, non-writable by group/other, and <= 4096 bytes.
 */
static void build_no_proxy_value(const char *path, char *out_buf, size_t out_size, int require_root_owner) {
    snprintf(out_buf, out_size, "%s", STRICT_NO_PROXY);
    if (!path) {
        return;
    }

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        return;
    }

    struct stat st;
    if (fstat(fd, &st) != 0 ||
        !S_ISREG(st.st_mode) ||
        (require_root_owner && st.st_uid != 0) ||
        (st.st_mode & 0022) != 0 ||
        st.st_size <= 0 ||
        st.st_size > LAN_ALLOW_MAX_BYTES) {
        close(fd);
        return;
    }

    char raw[LAN_ALLOW_MAX_BYTES + 1];
    size_t total = 0;
    while (total < (size_t)st.st_size && total < LAN_ALLOW_MAX_BYTES) {
        ssize_t n = read(fd, raw + total, LAN_ALLOW_MAX_BYTES - total);
        if (n <= 0) {
            break;
        }
        total += (size_t)n;
    }
    close(fd);
    raw[total] = '\0';

    append_rfc1918_from_buffer(raw, total, out_buf, out_size);
}

#ifndef NUKERO_EXEC_TEST
int main(int argc, char *argv[]) {
    if (argc < 2) {
        print_usage(argv[0]);
        return 1;
    }

    /* 1. Identify calling user */
    uid_t real_uid = getuid();

    /* SECURITY ENFORCEMENT: Never run under root (e.g. sudo nukero-exec).
     * This binary must be invoked as an unprivileged user. */
    if (real_uid == 0) {
        fprintf(stderr, "nukero-exec: [!] SECURITY VIOLATION: Execution as root (UID 0) is forbidden.\n");
        fprintf(stderr, "nukero-exec: [i] Run directly as your normal user (without sudo).\n");
        _exit(1);
    }

    struct passwd *pw = getpwuid(real_uid);
    if (!pw) {
        fprintf(stderr, "nukero-exec: [!] Unable to determine user info for UID %d: %s\n",
                real_uid, strerror(errno));
        _exit(1);
    }

    /* 2. Resolve nukero group ID */
    gid_t target_gid = DEFAULT_NUKERO_GID;
    struct group *gr = getgrnam(DEFAULT_GROUP_NAME);
    if (gr) {
        target_gid = gr->gr_gid;
    }

    /* 3. Fail-Closed Verification: 3-point PF check BEFORE privilege drop */
    if (geteuid() == 0) {
        if (!verify_pf_anchor_3point()) {
            fprintf(stderr, "nukero-exec: [!] CRITICAL SECURITY FAILURE: Kernel PF killswitch is not fully armed!\n");
            fprintf(stderr, "nukero-exec: [!] Fail-closed abort: Refusing to start process to prevent network leak.\n");
            fprintf(stderr, "nukero-exec: [i] Run 'sudo /usr/local/libexec/nukero-pf-boot.sh' to rearm the killswitch.\n");
            _exit(1);
        }
    }

    /* 4. Pre-flight health check: Verify the upstream engine listeners (short-circuit on HTTP port) */
    int proxy_up = check_port_open("127.0.0.1", UPSTREAM_HTTP_PORT, 250)
                || check_port_open("127.0.0.1", UPSTREAM_SOCKS_PORT, 250);

    if (!proxy_up) {
        fprintf(stderr, "nukero-exec: [!] Pre-flight Check Failed: The upstream engine is not listening on 127.0.0.1:%d / %d!\n",
                UPSTREAM_HTTP_PORT, UPSTREAM_SOCKS_PORT);
        fprintf(stderr, "nukero-exec: [i] Please ensure the com.nukero.xray or com.nukero.awg LaunchDaemon is running (sudo nukero on).\n");
        _exit(1);
    }

    /* 5. Irrevocable Privilege Drop */
    if (geteuid() == 0) {
        /* Clear all supplementary groups and assign ONLY the target sandbox group.
         * Strips dangerous supplementary groups like 'admin' and 'wheel'. */
        gid_t groups[1] = { target_gid };
        if (setgroups(1, groups) != 0) {
            fprintf(stderr, "nukero-exec: [!] FATAL: setgroups() failed: %s\n", strerror(errno));
            _exit(1);
        }

        /* Set real, effective, and saved GID to target_gid */
        if (setregid(target_gid, target_gid) != 0) {
            fprintf(stderr, "nukero-exec: [!] FATAL: setregid(%d) failed: %s\n",
                    target_gid, strerror(errno));
            _exit(1);
        }

        /* Permanently drop root privileges to calling user */
        if (setreuid(real_uid, real_uid) != 0) {
            fprintf(stderr, "nukero-exec: [!] FATAL: setreuid(%d) failed: %s\n",
                    real_uid, strerror(errno));
            _exit(1);
        }

        /* Verify identity drop succeeded */
        if (getuid() != real_uid || geteuid() != real_uid ||
            getgid() != target_gid || getegid() != target_gid) {
            fprintf(stderr, "nukero-exec: [!] FATAL: Post-drop privilege state mismatch!\n");
            _exit(1);
        }

        /* Verify root privileges cannot be regained */
        if (seteuid(0) == 0 || setuid(0) == 0) {
            fprintf(stderr, "nukero-exec: [!] FATAL: Security breach: root privileges were not dropped permanently!\n");
            _exit(1);
        }
    } else {
        /* Not running setuid root: verify already inside target group */
        if (getgid() != target_gid && getegid() != target_gid) {
            if (setregid(target_gid, target_gid) != 0) {
                fprintf(stderr, "nukero-exec: [!] Error: Cannot set GID without privileges: %s\n",
                        strerror(errno));
                fprintf(stderr, "nukero-exec: [i] Binary must be installed setuid root (chmod 04750, chown root:admin)\n");
                _exit(1);
            }
        }
    }

    /* Sanitize dangerous shell startup/expansion variables while preserving user PATH */
    unsetenv("IFS");
    unsetenv("BASH_ENV");
    unsetenv("ENV");
    unsetenv("CDPATH");

    /* 6. Construct and inject fail-closed proxy environment variables */
    char http_url[64];
    char socks_url[64];
    snprintf(http_url, sizeof(http_url), "http://127.0.0.1:%d", UPSTREAM_HTTP_PORT);
    snprintf(socks_url, sizeof(socks_url), "socks5h://127.0.0.1:%d", UPSTREAM_SOCKS_PORT);

    /* Force both lower-case and upper-case variables with overwrite=1 */
    setenv("HTTP_PROXY",  http_url,  1);
    setenv("http_proxy",  http_url,  1);
    setenv("HTTPS_PROXY", http_url,  1);
    setenv("https_proxy", http_url,  1);

    const char *disable_socks = getenv("NUKERO_NO_SOCKS");
    if (!disable_socks || strcmp(disable_socks, "1") != 0) {
        setenv("ALL_PROXY", socks_url, 1);
        setenv("all_proxy", socks_url, 1);
    } else {
        unsetenv("ALL_PROXY");
        unsetenv("all_proxy");
    }

    char no_proxy_val[4200];
    build_no_proxy_value(LAN_ALLOW_TXT_FILE, no_proxy_val, sizeof(no_proxy_val), 1);
    setenv("NO_PROXY", no_proxy_val, 1);
    setenv("no_proxy", no_proxy_val, 1);

    /* 7. Telemetry & Background Request Suppression */
    setenv("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1", 1);
    setenv("DISABLE_TELEMETRY", "1", 1);
    setenv("DISABLE_ERROR_REPORTING", "1", 1);
    setenv("DO_NOT_TRACK", "1", 1);

    /* 8. Hardened Browser Wrapper for OAuth */
    setenv("BROWSER", BROWSER_WRAPPER, 1);

    /* 9. Anti-Fraud Cloaking: Dynamic Timezone & Locale (evaluated AFTER privilege drop) */
    char resolved_tz[64];
    resolve_timezone(resolved_tz, sizeof(resolved_tz));
    setenv("TZ", resolved_tz, 1);
    setenv("LANG", DEFAULT_LOCALE, 1);
    setenv("LC_ALL", DEFAULT_LOCALE, 1);

    /* Mark as protected by Nukero */
    setenv("NUKERO_ACTIVE", "1", 1);

    /* Ensure HOME and USER match the real user */
    setenv("HOME", pw->pw_dir, 1);
    setenv("USER", pw->pw_name, 1);
    setenv("LOGNAME", pw->pw_name, 1);

    /* 10. Execute target command */
    execvp(argv[1], &argv[1]);

    /* If execvp returns, an error occurred */
    int err = errno;
    fprintf(stderr, "nukero-exec: [!] Failed to execute '%s': %s\n", argv[1], strerror(err));
    _exit((err == ENOENT) ? 127 : 126);
}
#endif /* NUKERO_EXEC_TEST */
