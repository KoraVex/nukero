"""Unprivileged PF editor and launcher tests. No system PF commands are run."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class PFDeadlines(unittest.TestCase):
    def test_render_error_cannot_look_like_unchanged_file(self):
        src = (ROOT / "src/pf/nukero-pf-boot.sh").read_text()
        editor = src[src.index("nukero_edit_pf() ("):src.index("# End PF editor")]
        with tempfile.TemporaryDirectory() as tmp:
            conf = Path(tmp) / "pf.conf"
            conf.write_text("unchanged\n")
            for code in (0, 2):
                run = subprocess.run(["bash", "-c", editor + """
                    pfctl() { [[ "$1" == -sr ]] || exit 99; }
                    awk() { cat "$conf"; return "$status"; }
                    conf=$1
                    status=$2
                    nukero_edit_pf "$conf" unlink
                """, "test", str(conf), str(code)], timeout=4)
                self.assertEqual(run.returncode == 0, code == 0)
                self.assertEqual(list(Path(tmp).iterdir()), [conf])

    def test_launcher_bounds_child_lifetime_and_rejects_missing_status(self):
        src = (ROOT / "src/nukero_exec.c").read_text()
        self.assertIn('execve("/sbin/pfctl"', src)
        src = src.replace('execve("/sbin/pfctl"', 'fake_exec("/sbin/pfctl"')
        self.assertIn("#define PF_JOB_TIMEOUT_MS 5000\n", src)
        src = src.replace("PF_JOB_TIMEOUT_MS 5000", "PF_JOB_TIMEOUT_MS 150")
        with tempfile.TemporaryDirectory() as tmp:
            probe = Path(tmp) / "probe.c"
            probe.write_text(r"""
#include <unistd.h>
#include <string.h>
static void fake_exec(const char *p, char *const *a, char *const *e) {
    if (!strcmp(a[0], "eof")) { close(1); sleep(2); }
    if (!strcmp(a[0], "busy")) { for (;;) if (write(1, "1234", 4) < 0) break; }
    _exit(0);
}
#define main unused_launcher_main
""" + src + r"""
#undef main
static void wake(int sig) { (void)sig; }
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    if (!strcmp(argv[1], "reaped")) signal(SIGCHLD, SIG_IGN);
    if (!strcmp(argv[1], "busy")) { signal(SIGALRM, wake); ualarm(10000, 10000); }
    char output[10];
    const char *args[] = {argv[1], NULL};
    pfctl_job_t job = {args, output, sizeof(output), 0, -1, -1, -1};
    run_pfctl_jobs_parallel(&job, 1);
    return (job.rc == 0) == (!strcmp(argv[1], "ok")) ? 0 : 1;
}
""")
            binary = Path(tmp) / "probe"
            subprocess.run(["clang", str(probe), "-o", str(binary)], check=True)
            for case in ("ok", "eof", "reaped", "busy"):
                with self.subTest(case=case):
                    subprocess.run([str(binary), case], timeout=1.5, check=True)
