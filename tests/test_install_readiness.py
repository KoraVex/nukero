"""Exercise installer gates with isolated commands and files, without launchd or PF."""
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COMMON = ROOT / "scripts/backend-common.sh"
INSTALL = (ROOT / "install.sh").read_text()


class InstallReadiness(unittest.TestCase):
    def simulate(self, failure="", mode="on", budget=2):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(["/bin/bash", "-c", r'''
set -euo pipefail
source "$1"
cd "$2"
failure=$3
mode=$4
budget=$5
echo "$mode" > desired
launchctl() {
    [[ "$failure" != "$1" ]] || return 1
    if [[ "$1" == kickstart ]]; then
        [[ "$failure" != already && "$2" != -k ]] || return 1
        touch started
    fi
    if [[ "$1" == print ]]; then
        # Stall only the first readiness probe. The independent startup check
        # has its own four-second budget and is not the subject of this case.
        if [[ "$failure" == hang && "$2" == system/com.nukero.netwatch ]]; then
            /bin/sleep 3
        fi
        [[ "$2" != system/com.nukero.awg ]] || return 113
        [[ "$2" == system/com.nukero.netwatch || "$mode" == on ]] || return 113
        if [[ "$failure" == crash && "$2" == system/com.nukero.singbox ]]; then
            [[ ! -e seen ]] || return 113
            touch seen
        fi
        # launchd holds back a job that exited early; the installer must outwait it.
        if [[ "$failure" == slow && "$2" == system/com.nukero.singbox ]] && (( SECONDS < 4 )); then
            echo 'state = spawn scheduled'; return 0
        fi
        if [[ "$failure" == kickstart && ! -f started ]]; then echo 'state = waiting'; return 0; fi
        echo 'state = running'
    fi
}
nc() { [[ "$failure" != port ]]; }
ifconfig() { echo 'utun99: flags=8051<UP,POINTOPOINT,RUNNING>'; }
pfctl() {
    case "$*" in
        '-s info') echo 'Status: Enabled' ;;
        '-sr') echo 'anchor "nukero" all' ;;
        '-a nukero -s rules')
            if [[ "$mode" == on ]]; then echo 'block return out quick all'; fi ;;
    esac
}
cli() {
    if [[ "$1" == dns-sync && "$failure" == dns ]]; then return 1; fi
    echo '{"status":"ok"}'
}
nukero_install_step bootstrap 1 launchctl bootstrap system test
nukero_start_if_needed com.nukero.xray
nukero_wait_ready "$mode" com.nukero.xray com.nukero.awg cli "$budget" 1
test "$(cat desired)" = "$mode"
''', "test", str(COMMON), tmp, failure, mode, str(budget)], capture_output=True, text=True, timeout=20)
            return result

    def test_bootstrap_running_job_is_not_killed_again(self):
        result = self.simulate("already")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("launchctl kickstart -k", INSTALL)

    def test_success_and_retry(self):
        for mode in ("on", "off"):
            result = self.simulate(mode=mode)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_slow_service_start_does_not_fail_the_install(self):
        self.assertNotEqual(self.simulate("slow", budget=2).returncode, 0)
        result = self.simulate("slow", budget=12)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_readiness_failure_names_the_component(self):
        self.assertIn("port-18088=closed", self.simulate("port").stderr)

    def reload(self, bootstrap_failures):
        with tempfile.TemporaryDirectory() as tmp:
            return subprocess.run(["/bin/bash", "-c", r'''
set -euo pipefail
source "$1"; cd "$2"; failures=$3
launchctl() {
    echo "$1" >> calls
    case "$1" in
        bootout) return 36 ;;
        print) [[ "$(grep -c print calls)" -ge 3 ]] && return 113; return 0 ;;
        bootstrap) [[ "$(grep -c bootstrap calls)" -gt "$failures" ]] || {
            echo "Bootstrap failed: 5: Input/output error" >&2
            echo "Try re-running the command as root for richer errors." >&2
            return 5; } ;;
    esac
}
rc=0; nukero_reload_service com.nukero.awg x.plist || rc=$?
tr '\n' ' ' < calls; exit "$rc"
''', "test", str(COMMON), tmp, str(bootstrap_failures)], capture_output=True, text=True, timeout=20)

    def test_installed_files_lose_browser_quarantine(self):
        """launchd refuses a quarantined plist, and cp (even -X) carries the attribute over."""
        for blocked in (False, True):
            with self.subTest(blocked=blocked), tempfile.TemporaryDirectory() as tmp:
                src, dst = Path(tmp, "src.plist"), Path(tmp, "dst.plist")
                src.write_text("payload")
                subprocess.run(["/usr/bin/xattr", "-w", "com.apple.quarantine",
                                "01c3;65a00000;Safari;", str(src)], check=True)
                stub = 'xattr() { [[ "$1" == -d ]] || /usr/bin/xattr "$@"; }; ' if blocked else ""
                result = subprocess.run(
                    ["/bin/bash", "-c", 'set -euo pipefail; source "$1"; ' + stub +
                     'nukero_install_file "$(id -un):$(id -gn)" 644 "$2" "$3"',
                     "test", str(COMMON), str(src), str(dst)], capture_output=True, text=True, timeout=20)
                if blocked:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("quarantine", result.stderr)
                    self.assertFalse(dst.exists())
                    continue
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(dst.read_text(), "payload")
                left = subprocess.run(["/usr/bin/xattr", str(dst)], capture_output=True, text=True).stdout
                self.assertNotIn("com.apple.quarantine", left)

    def test_reload_waits_for_the_old_job_and_retries(self):
        result = self.reload(1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.split(), ["bootout", "print", "print", "print", "bootstrap", "bootstrap"])
        result = self.reload(9)
        self.assertNotEqual(result.returncode, 0)
        # The app shows only the last line, so launchd's own reason must be on it.
        self.assertEqual(result.stderr.strip().splitlines()[-1],
                         "[!] Installation failed: bootstrap com.nukero.awg: Bootstrap failed: 5: Input/output error")

    def test_failures_are_bounded_and_name_the_step(self):
        for failure in ("bootstrap", "kickstart", "dns", "port", "hang", "crash"):
            with self.subTest(failure=failure):
                result = self.simulate(failure)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(failure if failure in ("bootstrap", "kickstart", "dns") else "readiness", result.stderr)

    def test_hash_published_only_after_verification(self):
        self.assertIn("backend.pending", INSTALL)
        self.assertLess(INSTALL.index("backend.pending"), INSTALL.index('mv -f "${NETWATCH_TMP}"'))
        self.assertLess(INSTALL.index("nukero_wait_ready"), INSTALL.index('mv -f "${HASH_TMP}"'))
        self.assertIn("backend.pending", (ROOT / "update.sh").read_text())
