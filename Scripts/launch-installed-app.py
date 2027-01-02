import os
import re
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
        process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as error:
        report(f"phase={phase} error {label} elapsed={time.monotonic() - start:.3f}s errno={error.errno}")
        sys.exit(f"E2E failure: could not start {tool}.")
    with process:
        try:
            stdout, stderr = process.communicate(timeout=max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired as error:
            status = process.poll()
            leader = "running" if status is None else f"exit:{status}"
            pipes = [name for name in ("stdout", "stderr") if not getattr(process, name).closed]
            process.kill()
            process.wait()
            if pipes:
                stdout, stderr = error.stdout or b"", error.stderr or b""
            else:
                stdout, stderr = process.communicate()
            report(f"phase={phase} timeout {label} elapsed={time.monotonic() - start:.3f}s "
                   f"leader={leader} open={','.join(pipes) or 'none'} "
                   f"stdout={describe(stdout, bundle)} stderr={describe(stderr, bundle)}")
            sys.exit(failure)
        except BaseException:
            process.kill()
            raise
    report(f"phase={phase} end {label} elapsed={time.monotonic() - start:.3f}s exit={process.returncode} "
           f"stdout={describe(stdout, bundle)} stderr={describe(stderr, bundle)}")
    return process.returncode, stdout, stderr


def snapshot_state(command, bundle):
    report(f"host_load_1m={os.getloadavg()[0]:.2f}")
    result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.DEVNULL, timeout=2, check=False)
    if result.returncode:
        report(f"snapshot=exit:{result.returncode}")
        return
    app = springboard = "unseen"
    for line in result.stdout.splitlines():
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
        except subprocess.TimeoutExpired:
            report("snapshot=timeout")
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
