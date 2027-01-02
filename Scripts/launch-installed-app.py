import os
import re
import select
import signal
import subprocess
import sys
import time
from itertools import count


def describe(data, bundle):
    sample = data[:4096]
    details = [f"{len(data)}B"]
    pid = re.fullmatch(re.escape(bundle.encode()) + rb": ([1-9][0-9]{0,9})\r?\n?", sample)
    if pid:
        details.append(f"pid={int(pid[1])}")
    for marker in ("FBSOpenApplicationServiceErrorDomain", "SBMainWorkspace", "NotFound", "Busy",
                   "CoreSimulator", "Connection refused", "timed out"):
        if marker.encode() in sample:
            details.append(marker.replace(" ", "_"))
    return ",".join(details)


def report(message):
    try:
        print(message, file=sys.stderr, flush=True)
    except OSError:
        return


def capture(command, deadline, stdin=None):
    cancelled = None

    def wake(signum, frame):
        nonlocal cancelled
        if signum != signal.SIGCHLD and cancelled is None:
            cancelled = signum

    reader, writer = os.pipe()
    os.set_blocking(writer, False)
    previous = signal.set_wakeup_fd(writer)
    handlers = {sig: signal.signal(sig, wake) for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGCHLD)}
    try:
        if cancelled or time.monotonic() >= deadline:
            return None, b"", b"", "not-started"
        with subprocess.Popen(command, stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
            try:
                stdout, stderr = bytearray(), bytearray()
                assert process.stdout is not None and process.stderr is not None
                pipes = {process.stdout.fileno(): ("stdout", stdout), process.stderr.fileno(): ("stderr", stderr)}
                while not cancelled and (pipes or process.poll() is None):
                    remaining = deadline - time.monotonic()
                    ready = select.select([reader, *pipes], [], [], remaining)[0] if remaining > 0 else []
                    if not ready or time.monotonic() >= deadline:
                        status = process.poll()
                        leader = "running" if status is None else f"exit:{status}"
                        opened = ",".join(name for name, _ in pipes.values()) or "none"
                        return status, stdout, stderr, f"leader={leader} open={opened}"
                    for stream in ready:
                        if stream == reader:
                            os.read(reader, 1024)
                            continue
                        chunk = os.read(stream, 32768)
                        if chunk:
                            pipes[stream][1].extend(chunk)
                        else:
                            del pipes[stream]
                return process.returncode, stdout, stderr, ""
            finally:
                if process.poll() is None:
                    process.kill()
    finally:
        signal.set_wakeup_fd(previous)
        os.close(reader)
        os.close(writer)
        for sig, handler in handlers.items():
            signal.signal(sig, handler)
        if cancelled:
            signal.signal(cancelled, signal.SIG_DFL)
            signal.raise_signal(cancelled)


def run(command, phase, attempt, deadline, bundle):
    tool = command[0] if command[0] in ("xcrun", "curl") else "process"
    start = time.monotonic()
    label = f"attempt={attempt} tool={tool}"
    if command[:3] == ["xcrun", "simctl", "launch"]:
        label += " simctl launch"
    failure = f"E2E failure: Simulator startup timed out during {tool} for {bundle}."
    if start >= deadline:
        report(f"phase={phase} expired {label} remaining=0s")
        sys.exit(failure)
    report(f"phase={phase} start {label} remaining={deadline - start:.3f}s")
    try:
        code, stdout, stderr, timeout = capture(command, deadline)
    except OSError as error:
        report(f"phase={phase} error {label} elapsed={time.monotonic() - start:.3f}s errno={error.errno}")
        sys.exit(f"E2E failure: could not start {tool}.")
    result = "timeout" if timeout else "end"
    report(f"phase={phase} {result} {label} elapsed={time.monotonic() - start:.3f}s "
           f"{timeout or f'exit={code}'} stdout={describe(stdout, bundle)} stderr={describe(stderr, bundle)}")
    if timeout:
        sys.exit(failure)
    return code, stdout, stderr


def snapshot_state(command, bundle):
    report(f"host_load_1m={os.getloadavg()[0]:.2f}")
    code, stdout, _, timeout = capture(command, time.monotonic() + 2, stdin=subprocess.DEVNULL)
    if timeout:
        report("snapshot=timeout")
        return
    if code:
        report(f"snapshot=exit:{code}")
        return
    app = springboard = "unseen"
    for line in stdout.splitlines():
        fields = line.split()
        if len(fields) != 3:
            continue
        pid, _, label = fields
        state = f"pid:{int(pid)}" if pid.isdigit() and len(pid) <= 10 else "no-pid"
        if label.startswith(f"UIKitApplication:{bundle}[".encode()):
            app = state
        elif label == b"com.apple.SpringBoard":
            springboard = state
    report(f"snapshot=launchctl app={app} springboard={springboard}")


def wait_for_retry(deadline):
    remaining = max(0, deadline - time.monotonic())
    time.sleep(min(2, remaining, max(0.1, remaining / 2)))


def report_denial(code, stdout, error, expected):
    if code != 1:
        cause = "unexpected-exit"
    elif stdout:
        cause = "unexpected-stdout"
    elif error[:len(expected)] == expected:
        cause = "extra-stderr"
    else:
        mismatch = next(i for i, line in enumerate(expected) if i >= len(error) or error[i] != line)
        cause = f"stderr-line-{mismatch + 1}"
    details = [f"retry-blocked={cause}", f"stderr-lines={len(error)}"]
    for text in error[:8]:
        header = re.fullmatch(
            r"(?:An error was encountered processing the command|Underlying error) "
            r"\(domain=([A-Z][A-Za-z0-9]{1,64}Domain|com\.apple\.[A-Za-z.]{1,64}), code=(-?[0-9]{1,10})\):",
            text,
        )
        if header:
            details.append(f"domain={header[1]} code={header[2]}")
        reason = re.match(
            r"The request was denied by service delegate \([A-Za-z]{1,64}\) for reason: "
            r"([A-Z][A-Za-z]{1,47})(?: \(|\.?$)", text,
        )
        if reason:
            details.append(f"reason={reason[1]}")
    report(" ".join(dict.fromkeys(details)))


def startup(bundle, launch, health, snapshot, deadline):
    denial = (
        "The request was denied by service delegate (SBMainWorkspace) for reason: "
        f'NotFound ("Application "{bundle}" is unknown to FrontBoard").'
    )
    unregistered = [
        "An error was encountered processing the command (domain=FBSOpenApplicationServiceErrorDomain, code=1):",
        f"Simulator device failed to launch {bundle}.",
        denial,
        "Underlying error (domain=FBSOpenApplicationServiceErrorDomain, code=1):",
        f'The request to open "{bundle}" failed.',
        denial,
    ]
    try:
        for attempt in count(1):
            code, stdout, stderr = run(launch, "launch", attempt, deadline, bundle)
            if not code:
                break
            error = [line.strip() for line in stderr.decode(errors="replace").splitlines()]
            if code != 1 or stdout or error != unregistered:
                report_denial(code, stdout, error, unregistered)
                sys.exit(code)
            report("retry=FrontBoard.NotFound")
            wait_for_retry(deadline)

        for attempt in count(1):
            if not run(health, "health", attempt, deadline, bundle)[0]:
                break
            wait_for_retry(deadline)
        if run(health, "confirm", 1, deadline, bundle)[0]:
            sys.exit("E2E failure: Simulator core REST API did not start.")
    except SystemExit:
        try:
            snapshot_state(snapshot, bundle)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            report(f"snapshot=unavailable error={type(error).__name__}")
        raise


if __name__ == "__main__":
    device, bundle, rest = sys.argv[1:]
    startup(
        bundle,
        ["xcrun", "simctl", "launch", device, bundle],
        ["curl", "--noproxy", "*", "-fsS", f"{rest}/rest/noauth/health"],
        ["xcrun", "simctl", "spawn", device, "launchctl", "list"],
        time.monotonic() + 180,
    )
