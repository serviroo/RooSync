import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

BUNDLE = "com.rooindustries.roosync"
DENIAL = (
    "The request was denied by service delegate (SBMainWorkspace) for reason: "
    f'NotFound ("Application "{BUNDLE}" is unknown to FrontBoard").'
)
NOT_FOUND = "\n".join([
    "An error was encountered processing the command (domain=FBSOpenApplicationServiceErrorDomain, code=1):",
    f"Simulator device failed to launch {BUNDLE}.",
    DENIAL,
    "Underlying error (domain=FBSOpenApplicationServiceErrorDomain, code=1):",
    f'The request to open "{BUNDLE}" failed.',
    DENIAL,
])
DRIVER = """
import json, runpy, signal, sys, time
signal.alarm(10)
startup = runpy.run_path("launch-installed-app.py")["startup"]
args, budget = json.loads(sys.argv[1])
startup(*args, time.monotonic() + budget)
"""


def python(code):
    return [sys.executable, "-c", "import signal; signal.alarm(3)\n" + code]


def start(launch, health=("true",), snapshot=("false",), budget=3, cancel=None):
    args = [sys.executable, "-c", DRIVER, json.dumps([[BUNDLE, launch, health, snapshot], budget])]
    with subprocess.Popen(args, cwd=Path(__file__).parent, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as driver:
        try:
            if cancel:
                cancel(driver)
            stdout, stderr = driver.communicate(timeout=7)
            return subprocess.CompletedProcess(args, driver.returncode, stdout, stderr)
        finally:
            if driver.poll() is None:
                driver.terminate()
                try:
                    driver.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    driver.kill()


class StartupTests(unittest.TestCase):
    def test_timeout_keeps_partial_evidence_not_raw_output(self):
        for close in ("", "os.close(1); os.close(2);"):
            with self.subTest(close=close):
                result = start(python(
                    f'import os, signal; os.write(1, b"{BUNDLE}: 123\\n"); '
                    'os.write(2, b"Busy private\\xff" + b"x"*50000); ' + close + 'signal.pause()'
                ), budget=1)
                self.assertEqual(result.returncode, 1)
                for marker in ("launch", "attempt=1", "elapsed=", "leader=running", "stdout=31B",
                               "pid=123", "stderr=50013B", "Busy", "timed out", "snapshot=exit:1"):
                    self.assertIn(marker, result.stderr)
                self.assertEqual(result.stdout, "")
                self.assertNotIn("private", result.stderr)
                self.assertLess(len(result.stderr), 1000)
                self.assertEqual(result.stderr.count("phase=launch start"), 1)

    def test_exited_leader_with_unclosed_pipe_is_not_success(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as receiver:
            path = tmp + "/pipe"
            receiver.bind(path)
            result = start(python(
                'import socket; s=socket.socket(socket.AF_UNIX,socket.SOCK_DGRAM); '
                f's.connect({path!r}); socket.send_fds(s,[b"x"],[1])'
            ), budget=1)
        self.assertEqual(result.returncode, 1)
        self.assertIn("leader=exit:0", result.stderr)
        self.assertIn("open=stdout", result.stderr)
        self.assertNotIn("phase=health", result.stderr)

    def test_only_exact_completed_denial_retries_and_health_must_pass_twice(self):
        with tempfile.TemporaryDirectory() as tmp:
            seen = Path(tmp) / "seen"
            launch = ["sh", "-c", 'test -e "$1" || { : > "$1"; echo "$2" >&2; exit 1; }', "sh", str(seen), NOT_FOUND]
            health = ["sh", "-c", 'printf h >> "$1"', "sh", str(seen)]
            result = start(launch, health)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr.count("phase=launch start"), 2)
            self.assertIn("retry=FrontBoard.NotFound", result.stderr)
            self.assertEqual(seen.read_text(), "hh")
            self.assertIn("phase=confirm", result.stderr)
        for message, stdout, code, cause in [
            (NOT_FOUND + "\nextra", "", 1, "extra-stderr"),
            (NOT_FOUND, "extra", 1, "unexpected-stdout"),
            (NOT_FOUND, "", 7, "unexpected-exit"),
            (NOT_FOUND.replace("NotFound", "Busy"), "", 1, "stderr-line-3"),
        ]:
            launch = ["sh", "-c", 'printf %s "$1"; echo "$2" >&2; exit "$3"', "sh", stdout, message, str(code)]
            result = start(launch, snapshot=["/missing/private"])
            self.assertEqual(result.returncode, code)
            self.assertEqual(result.stderr.count("phase=launch start"), 1)
            self.assertIn(f"retry-blocked={cause}", result.stderr)
            self.assertIn("snapshot=unavailable", result.stderr)
            self.assertNotIn("private", result.stderr)

    def test_completed_launch_reports_symbolic_error_without_raw_detail(self):
        message = (
            "An error was encountered processing the command (domain=SimLaunchErrorDomain, code=-42):\n"
            "The request was denied by service delegate (SBMainWorkspace) for reason: "
            'LaunchRestricted ("private").\n\x1b[31m::error::private\r##[warning]private\n'
        )
        result = start(python(f"import os, sys; os.write(2, {message.encode()!r} + b'x'*50000); sys.exit(1)"))
        self.assertEqual(result.returncode, 1)
        for field in ("exit=1", f"stderr={len(message) + 50000}B", "SBMainWorkspace",
                      "domain=SimLaunchErrorDomain", "code=-42", "reason=LaunchRestricted"):
            self.assertIn(field, result.stderr)
        for unsafe in ("private", "::", "##[", "\x1b"):
            self.assertNotIn(unsafe, result.stderr)
        self.assertLess(len(result.stderr), 1000)

    def test_expired_budget_never_starts_launch_or_retries_health(self):
        expired = start(["false"], budget=0)
        self.assertEqual(expired.returncode, 1)
        self.assertIn("phase=launch expired", expired.stderr)
        self.assertNotIn("phase=launch start", expired.stderr)
        stalled = start(["true"], python("import signal; signal.pause()"), budget=1)
        self.assertEqual(stalled.returncode, 1)
        self.assertIn("phase=health timeout", stalled.stderr)
        self.assertNotIn("phase=confirm", stalled.stderr)
        self.assertEqual(stalled.stderr.count("phase=launch start"), 1)

    def test_failed_confirmation_and_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            health = ["sh", "-c", 'test ! -e "$1" && : > "$1"', "sh", tmp + "/healthy"]
            result = start(["true"], health, python("import signal; signal.pause()"))
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stderr.count("phase=confirm start"), 1)
        self.assertIn("snapshot=timeout", result.stderr)
        self.assertIn("Simulator core REST API did not start", result.stderr)

    def test_missing_tool_keeps_failure_and_only_reports_target_state(self):
        state = f"234 0 UIKitApplication:{BUNDLE}[private]\n445 0 com.apple.SpringBoard\n888 0 unrelated"
        result = start(["/missing/private"], snapshot=["printf", "%s", state])
        self.assertEqual(result.returncode, 1)
        self.assertIn("could not start", result.stderr)
        self.assertIn("app=pid:234 springboard=pid:445", result.stderr)
        self.assertNotIn("private", result.stderr)
        self.assertNotIn("888", result.stderr.split("snapshot=")[-1])

    def test_stalled_fixture_expires_without_its_supervisor(self):
        result = subprocess.run(python("signal.pause()"), timeout=5, check=False)
        self.assertEqual(result.returncode, -signal.SIGALRM)

    def test_cancellation_reaps_child_without_retry_or_snapshot(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as ready:
            path = tmp + "/ready"
            ready.bind(path)
            ready.settimeout(3)
            for phase in ("launch", "health", "confirm", "snapshot"):
                for sig in (signal.SIGINT, signal.SIGTERM):
                    with self.subTest(phase=phase, sig=sig):
                        first = tmp + f"/first-{sig}"
                        fixture = python(f"""
import os, pathlib, socket, sys
if {phase!r} == "confirm" and not pathlib.Path({first!r}).exists():
    pathlib.Path({first!r}).touch()
    sys.exit(0)
with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sender:
    sender.sendto(str(os.getpid()).encode(), {path!r})
signal.pause()
""")

                        def cancel(driver, signum=sig):
                            pid = int(ready.recv(32))
                            driver.send_signal(signum)
                            driver.wait(timeout=3)
                            with self.assertRaises(ProcessLookupError):
                                os.kill(pid, 0)

                        result = start(
                            fixture if phase == "launch" else ["false" if phase == "snapshot" else "true"],
                            fixture if phase in ("health", "confirm") else ["true"],
                            fixture if phase == "snapshot" else ["false"],
                            cancel=cancel,
                        )
                        self.assertEqual(result.returncode, -sig, result.stderr)
                        if phase == "launch":
                            self.assertNotIn("phase=health", result.stderr)
                        self.assertNotIn("retry=", result.stderr)
                        self.assertNotIn("snapshot=", result.stderr)


if __name__ == "__main__":
    unittest.main()
