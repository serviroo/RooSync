import subprocess
import sys
import time

device, bundle, rest = sys.argv[1:]
deadline = time.monotonic() + 180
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


def run(command):
    remaining = deadline - time.monotonic()
    failure = f"E2E failure: Simulator startup timed out during {command[0]} for {bundle}."
    if remaining <= 0:
        sys.exit(failure)
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=remaining)
    except subprocess.TimeoutExpired:
        sys.exit(failure)


def wait_for_retry():
    remaining = max(0, deadline - time.monotonic())
    time.sleep(min(2, remaining, max(0.1, remaining / 2)))


while True:
    launch = run(["xcrun", "simctl", "launch", device, bundle])
    sys.stderr.write(launch.stderr)
    if launch.returncode == 0:
        break
    error = [line.strip() for line in launch.stderr.splitlines()]
    if launch.returncode != 1 or launch.stdout or error != unregistered:
        sys.exit(launch.returncode)
    wait_for_retry()

health = ["curl", "--noproxy", "*", "-fsS", f"{rest}/rest/noauth/health"]
while run(health).returncode:
    wait_for_retry()
result = run(health)
if result.returncode:
    sys.stderr.write(result.stderr)
    sys.exit(f"E2E failure: Simulator core REST API did not start on {rest}.")
