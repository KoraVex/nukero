/*
 * nukero_gid890_exec.c - Fail-closed privilege-drop trampoline for Nukero GID 890 probes.
 *
 * Installed at /usr/local/libexec/nukero-gid890-exec (0755 root:wheel, NO setuid bit).
 * Must be invoked by root (e.g. from nukero CLI). Before any dyld/Swift runtime code runs
 * in the worker, this tiny pure-C binary:
 *   1. Refuses execution if geteuid() != 0 (fail-closed).
 *   2. Closes all inherited file descriptors >= 3 (so state.lock or secrets cannot leak).
 *   3. Resolves "nobody" via getpwnam() (fail-closed if missing; on macOS uid is (uid_t)-2).
 *   4. Drops supplementary groups and privileges in strict order:
 *        setgroups([890]) -> setregid(890, 890) -> setreuid(nobody, nobody)
 *   5. Verifies uid/euid/gid/egid, verifies getgroups() == [890], and verifies root cannot
 *      be regained (seteuid(0) == -1 && setuid(0) == -1).
 *   6. Execs the hardcoded /usr/local/libexec/nukero-probe with a fixed minimal argv/envp
 *      (caller arguments and environment are never forwarded).
 */

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <libproc.h>
#include <limits.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/types.h>
#include <unistd.h>

#define NUKERO_SANDBOX_GID 888
#define NUKERO_PROXY_GID 889
#define NUKERO_TUN_GID 890
#define TARGET_PROBE_BIN "/usr/local/libexec/nukero-probe"

static void close_inherited_fds(void) {
    pid_t self_pid = getpid();
    int needed = proc_pidinfo(self_pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (needed > 0) {
        size_t cap = (size_t)needed + 16 * sizeof(struct proc_fdinfo);
        struct proc_fdinfo stack_buf[256];
        struct proc_fdinfo *fds = stack_buf;
        if (cap > sizeof(stack_buf)) {
            fds = (struct proc_fdinfo *)malloc(cap);
        }
        if (fds != NULL) {
            int nbytes = proc_pidinfo(self_pid, PROC_PIDLISTFDS, 0, fds, (int)cap);
            if (nbytes >= 0) {
                int count = nbytes / (int)sizeof(struct proc_fdinfo);
                for (int i = 0; i < count; ++i) {
                    if (fds[i].proc_fd >= 3) {
                        (void)close(fds[i].proc_fd);
                    }
                }
                if (fds != stack_buf) {
                    free(fds);
                }
                return;
            }
            if (fds != stack_buf) {
                free(fds);
            }
        }
    }

    long max_fd = 4096;
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur != RLIM_INFINITY) {
        if (rl.rlim_cur > 3 && rl.rlim_cur <= 65536) {
            max_fd = (long)rl.rlim_cur;
        } else if (rl.rlim_cur > 65536) {
            max_fd = 65536;
        }
    } else {
        long sc = sysconf(_SC_OPEN_MAX);
        if (sc > 3 && sc <= 65536) {
            max_fd = sc;
        }
    }
    for (int fd = 3; fd < (int)max_fd; ++fd) {
        (void)close(fd);
    }
}

int main(int argc, char *argv[]) {
    int no_bypass = 0;
    if (argc == 2 && strcmp(argv[1], "--no-bypass") == 0) {
        no_bypass = 1;
    } else if (argc != 1) {
        fprintf(stderr, "nukero-gid890-exec: unexpected arguments\n");
        _exit(2);
    }

    /* 0. Require root: no setuid bit is set on this binary; caller must already be root. */
    if (geteuid() != 0) {
        fprintf(stderr, "nukero-gid890-exec: must be run as root (euid=0)\n");
        _exit(1);
    }

    /* 1. Close all inherited descriptors >= 3 (stdin/stdout/stderr remain open). */
    close_inherited_fds();

    /* 2. Resolve 'nobody' via getpwnam (fail-closed; never guess numeric UID). */
    errno = 0;
    struct passwd *pw = getpwnam("nobody");
    if (pw == NULL) {
        fprintf(stderr, "nukero-gid890-exec: system user 'nobody' not found\n");
        _exit(1);
    }
    uid_t nobody_uid = pw->pw_uid;
    gid_t target_gid = no_bypass ? pw->pw_gid : (gid_t)NUKERO_TUN_GID;
    if (no_bypass && (target_gid == (gid_t)NUKERO_SANDBOX_GID ||
                      target_gid == (gid_t)NUKERO_PROXY_GID ||
                      target_gid == (gid_t)NUKERO_TUN_GID)) {
        fprintf(stderr, "nukero-gid890-exec: nobody gid collides with Nukero privileged GID\n");
        _exit(1);
    }

    /* 3. Drop supplementary groups and credentials in strict order:
     *    setgroups([890]) -> setregid(890, 890) -> setreuid(nobody, nobody). */
    gid_t groups[1] = { target_gid };
    if (setgroups(1, groups) != 0) {
        fprintf(stderr, "nukero-gid890-exec: setgroups([%u]) failed: %s\n",
                (unsigned int)target_gid, strerror(errno));
        _exit(1);
    }
    if (setregid(target_gid, target_gid) != 0) {
        fprintf(stderr, "nukero-gid890-exec: setregid(%u) failed: %s\n",
                (unsigned int)target_gid, strerror(errno));
        _exit(1);
    }
    if (setreuid(nobody_uid, nobody_uid) != 0) {
        fprintf(stderr, "nukero-gid890-exec: setreuid(%u) failed: %s\n",
                (unsigned int)nobody_uid, strerror(errno));
        _exit(1);
    }

    /* 4. Post-drop verification: exact UID/GID, exact supplementary group list, irrevocable drop. */
    if (getuid() != nobody_uid || geteuid() != nobody_uid ||
        getgid() != target_gid || getegid() != target_gid) {
        fprintf(stderr, "nukero-gid890-exec: post-drop identity mismatch\n");
        _exit(1);
    }

    gid_t actual_groups[16];
    int ngroups = getgroups(16, actual_groups);
    if (ngroups != 1 || actual_groups[0] != target_gid) {
        fprintf(stderr, "nukero-gid890-exec: post-drop supplementary groups mismatch (count=%d)\n",
                ngroups);
        _exit(1);
    }

    if (seteuid(0) == 0 || setuid(0) == 0) {
        fprintf(stderr, "nukero-gid890-exec: root privileges were not dropped irrevocably\n");
        _exit(1);
    }

    /* 5. Exec the hardcoded probe worker with sanitized argv and minimal environment. */
    char *const target_argv[] = {
        (char *)TARGET_PROBE_BIN,
        NULL
    };
    char *const target_envp[] = {
        (char *)"PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        (char *)"LANG=C",
        NULL
    };

    execve(TARGET_PROBE_BIN, target_argv, target_envp);

    int err = errno;
    fprintf(stderr, "nukero-gid890-exec: execve(%s) failed: %s\n",
            TARGET_PROBE_BIN, strerror(err));
    _exit((err == ENOENT) ? 127 : 126);
}
