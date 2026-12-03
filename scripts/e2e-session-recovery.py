#!/usr/bin/env python3
# ABOUTME: End-to-end acceptance test for #51: a long-lived pontemac-server keeps working across Pontemac restarts.
# ABOUTME: Drives the installed app's CLI over stdio, quitting and relaunching Pontemac.app between requests.
"""Usage: scripts/e2e-session-recovery.py [restart] [app_down_start] [request_while_down] [trusted_reconnect_silent]

Runs against /Applications/Pontemac.app (make install first). Quits and
relaunches Pontemac, and leaves it running at the end. Uses the read-only
reminders_lists tool, so it needs Reminders permission already granted.
"""
import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from datetime import datetime, timedelta

APP = "/Applications/Pontemac.app"
CLI = f"{APP}/Contents/MacOS/pontemac-server"
CONFIG = os.path.expanduser(
    "~/Library/Containers/com.joecotellese.pontemac/Data/Library/Application Support/iMCP/transport.json"
)
# A trusted client name, so the app auto-approves without a dialog.
CLIENT_NAME = "inspector-cli"
PROBE_TOOL = "reminders_lists"


class Failure(Exception):
    pass


def app_port():
    with open(CONFIG) as f:
        return json.load(f).get("httpPort", 9847)


def app_healthy():
    try:
        url = f"http://127.0.0.1:{app_port()}/health"
        return urllib.request.urlopen(url, timeout=1).status == 200
    except Exception:
        return False


def wait_until(predicate, seconds, what):
    end = time.time() + seconds
    while time.time() < end:
        if predicate():
            return
        time.sleep(0.5)
    raise Failure(f"timed out waiting for {what}")


def quit_app():
    subprocess.run(["osascript", "-e", 'quit app "Pontemac"'], check=False, capture_output=True)
    wait_until(lambda: not app_healthy(), 30, "Pontemac to quit")
    # /health stops answering before the process exits; `open -a` on an exiting app fails.
    wait_until(lambda: not app_running(), 30, "Pontemac process to exit")


def app_running():
    return subprocess.run(["pgrep", "-f", f"{APP}/Contents/MacOS/Pontemac$"], capture_output=True).returncode == 0


def launch_app():
    result = subprocess.run(["open", "-a", APP], capture_output=True, text=True)
    if result.returncode != 0:
        raise Failure(f"open -a failed ({result.returncode}): {result.stderr.strip()}")
    wait_until(app_healthy, 30, "Pontemac to serve /health")


class CLIProcess:
    def __init__(self):
        self.stderr = tempfile.NamedTemporaryFile(prefix="pontemac-server-", suffix=".log", delete=False)
        self.proc = subprocess.Popen(
            [CLI], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr, text=True
        )
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.stdin, self.stdout = self.proc.stdin, self.proc.stdout
        self.lines = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()
        self.next_id = 1

    def _read(self):
        for line in self.stdout:
            self.lines.put(line)

    def alive(self):
        return self.proc.poll() is None

    def notify(self, method):
        self._write({"jsonrpc": "2.0", "method": method})

    def request(self, method, params=None, timeout=60):
        request_id = self.send(method, params)
        return self.receive(method, request_id, timeout)

    def send(self, method, params=None):
        request_id = self.next_id
        self.next_id += 1
        message = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        self._write(message)
        return request_id

    def receive(self, method, request_id, timeout=60):
        try:
            response = json.loads(self.lines.get(timeout=timeout))
        except queue.Empty:
            raise Failure(f"no response to {method} within {timeout}s{self.stderr_hint()}")
        if response.get("id") != request_id:
            raise Failure(f"{method}: expected id {request_id}, got {response}")
        return response

    def initialize(self):
        self.send_initialize()
        self.finish_initialize()

    def send_initialize(self):
        params = {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": CLIENT_NAME, "version": "0"}}
        self.pending_initialize = self.send("initialize", params)

    def finish_initialize(self):
        response = self.receive("initialize", self.pending_initialize)
        expect_result("initialize", response, self)
        self.notify("notifications/initialized")

    def call_probe(self, label):
        response = self.request("tools/call", {"name": PROBE_TOOL, "arguments": {}})
        expect_result(label, response, self)
        if response["result"].get("isError"):
            raise Failure(f"{label}: tool returned isError: {response['result']}")

    def _write(self, message):
        if not self.alive():
            raise Failure(f"pontemac-server exited with code {self.proc.returncode}{self.stderr_hint()}")
        self.stdin.write(json.dumps(message) + "\n")
        self.stdin.flush()

    def stderr_hint(self):
        with open(self.stderr.name) as f:
            lines = [l.strip() for l in f if l.strip()]
        return ("; stderr: " + " | ".join(lines[-3:])) if lines else ""

    def close(self):
        if self.alive():
            self.stdin.close()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        os.unlink(self.stderr.name)


def expect_result(label, response, cli):
    if "error" in response:
        raise Failure(f"{label}: got error {response['error']}{cli.stderr_hint()}")
    if "result" not in response:
        raise Failure(f"{label}: no result in {response}")


def test_restart():
    """AC1: after Pontemac restarts, the same CLI's next tools/call succeeds."""
    launch_app()
    cli = CLIProcess()
    try:
        cli.initialize()
        cli.call_probe("tools/call before restart")
        quit_app()
        launch_app()
        cli.call_probe("tools/call after restart")
    finally:
        cli.close()


def test_app_down_start():
    """AC2: a CLI started while Pontemac is down survives, and works once the app launches."""
    quit_app()
    cli = CLIProcess()
    try:
        time.sleep(3)
        if not cli.alive():
            raise Failure(f"pontemac-server exited with code {cli.proc.returncode} while app was down{cli.stderr_hint()}")
        launch_app()
        cli.initialize()
        cli.call_probe("tools/call after late app launch")
    finally:
        cli.close()
        launch_app()


def test_request_while_down():
    """AC2: initialize sent while Pontemac is down waits, then succeeds once the app launches.

    Real clients send initialize as soon as they spawn the CLI, so the request has to
    survive refused connections rather than arrive after the app is already up.
    """
    quit_app()
    cli = CLIProcess()
    try:
        cli.send_initialize()
        time.sleep(3)
        launch_app()
        cli.finish_initialize()
        cli.call_probe("tools/call after initialize sent while app was down")
    finally:
        cli.close()
        launch_app()


def app_pid():
    out = subprocess.run(["pgrep", "-f", f"{APP}/Contents/MacOS/Pontemac$"], capture_output=True, text=True).stdout.split()
    if len(out) != 1:
        raise Failure(f"expected one Pontemac process, found {out}")
    return int(out[0])


def count_log_lines(pid, since, phrase):
    """Counts unified-log lines from Pontemac process `pid` since `since` that contain `phrase` (info level included)."""
    out = subprocess.run(
        ["/usr/bin/log", "show", "--info", "--start", since.strftime("%Y-%m-%d %H:%M:%S"),
         "--predicate", f'processIdentifier == {pid} AND eventMessage CONTAINS "{phrase}"', "--style", "compact"],
        capture_output=True, text=True, check=True,
    ).stdout
    return sum(1 for line in out.splitlines() if phrase in line)


def test_trusted_reconnect_silent():
    """#54: a trusted client connecting three times in one app run posts one "Client Connected" notification."""
    quit_app()
    since = datetime.now() - timedelta(seconds=1)
    launch_app()
    pid = app_pid()
    for attempt in range(3):
        cli = CLIProcess()
        try:
            cli.initialize()
            cli.call_probe(f"tools/call on connection {attempt + 1}")
        finally:
            cli.close()
    time.sleep(2)  # let the log catch up
    approvals = count_log_lines(pid, since, f"Client {CLIENT_NAME} is already trusted")
    notifications = count_log_lines(pid, since, f"Sent notification for client connection: {CLIENT_NAME}")
    if approvals != 3:
        raise Failure(f"expected 3 trusted auto-approvals, saw {approvals}")
    if notifications != 1:
        raise Failure(f"expected 1 Client Connected notification, saw {notifications}")


TESTS = {
    "restart": test_restart,
    "app_down_start": test_app_down_start,
    "request_while_down": test_request_while_down,
    "trusted_reconnect_silent": test_trusted_reconnect_silent,
}


def main(argv):
    names = argv or list(TESTS)
    unknown = [n for n in names if n not in TESTS]
    if unknown:
        print(f"unknown test(s): {', '.join(unknown)}; known: {', '.join(TESTS)}", file=sys.stderr)
        return 2
    failed = 0
    for name in names:
        try:
            TESTS[name]()
            print(f"PASS {name}")
        except Failure as error:
            failed += 1
            print(f"FAIL {name}: {error}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
