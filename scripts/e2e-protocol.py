#!/usr/bin/env python3
# ABOUTME: End-to-end acceptance test for #62: MCP 2026-07-28 and the older handshake through the installed Pontemac.
# ABOUTME: Talks to pontemac-server over stdio and to the app's HTTP port directly; reads only, changes nothing.
"""Usage: scripts/e2e-protocol.py

Runs against /Applications/Pontemac.app (make install, then relaunch Pontemac).
Uses the read-only reminders_lists tool and the trusted client "inspector-cli".
"""
import http.client
import json
import os
import queue
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor

CLI = "/Applications/Pontemac.app/Contents/MacOS/pontemac-server"
CONFIG = os.path.expanduser(
    "~/Library/Containers/com.joecotellese.pontemac/Data/Library/Application Support/iMCP/transport.json"
)
CLIENT = {"name": "inspector-cli", "version": "0"}
MODERN = "2026-07-28"


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def modern(method, request_id, params=None, version=MODERN):
    meta = {
        "io.modelcontextprotocol/protocolVersion": version,
        "io.modelcontextprotocol/clientCapabilities": {},
        "io.modelcontextprotocol/clientInfo": CLIENT,
    }
    return {"jsonrpc": "2.0", "id": request_id, "method": method, "params": {**(params or {}), "_meta": meta}}


class CLIProcess:
    def __enter__(self):
        self.process = subprocess.Popen(
            [CLI], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.lines = queue.Queue()
        threading.Thread(target=lambda: [self.lines.put(json.loads(l)) for l in self.process.stdout], daemon=True).start()
        return self

    def __exit__(self, *_):
        self.process.stdin.close()
        try:
            check(self.process.wait(timeout=10) == 0, "pontemac-server exited with an error")
        except subprocess.TimeoutExpired:
            self.process.kill()
            raise AssertionError("pontemac-server did not exit after stdin closed")

    def send(self, message):
        self.process.stdin.write(json.dumps(message) + "\n")
        self.process.stdin.flush()

    def ask(self, message):
        self.send(message)
        reply = self.lines.get(timeout=15)
        check(reply.get("id") == message["id"] and type(reply["id"]) is type(message["id"]), f"wrong id: {reply}")
        return reply


def test_modern_without_initialize():
    with CLIProcess() as cli:
        found = cli.ask(modern("server/discover", 0))
        check(MODERN in found["result"]["supportedVersions"], f"discover: {found}")
        first, second = (cli.ask(modern("tools/list", i))["result"] for i in (1, 2))
        check(first["tools"] and first["tools"] == second["tools"], "tools/list is empty or changes order")
        check(first["resultType"] == "complete" and first["ttlMs"] == 0 and first["cacheScope"], f"hints: {first.keys()}")
        call = cli.ask(modern("tools/call", 3, {"name": "reminders_lists", "arguments": {}}))
        check(not call["result"].get("isError"), f"tools/call: {call}")


def test_older_handshake():
    for version in ("2025-06-18", "2025-11-25"):
        with CLIProcess() as cli:
            opened = cli.ask({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
                "protocolVersion": version, "capabilities": {}, "clientInfo": CLIENT}})
            check(opened["result"]["protocolVersion"] == version, f"initialize: {opened}")
            cli.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
            call = cli.ask({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                            "params": {"name": "reminders_lists", "arguments": {}}})
            check(not call["result"].get("isError"), f"tools/call: {call}")


def test_errors_keep_ids():
    with CLIProcess() as cli:
        for request_id in (0, 1, 2, "a"):
            reply = cli.ask(modern("no/such", request_id))
            check(reply["error"]["code"] == -32601, f"unknown method: {reply}")
        reply = cli.ask(modern("tools/list", 5, version="2099-01-01"))
        check(reply["error"]["code"] == -32022 and MODERN in reply["error"]["data"]["supported"], f"version: {reply}")


def test_subscription_does_not_block():
    with CLIProcess() as cli:
        cli.send(modern("subscriptions/listen", 1, {"notifications": {"toolsListChanged": True}}))
        opened = cli.lines.get(timeout=15)
        check(opened.get("method") == "notifications/subscriptions/acknowledged", f"listen: {opened}")
        check("result" in cli.ask(modern("tools/list", 2)), "tools/list failed while subscribed")


def test_foreign_host_and_origin():
    with open(CONFIG) as f:
        port = json.load(f)["httpPort"]
    body = json.dumps(modern("tools/list", 1))
    base = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
            "MCP-Protocol-Version": MODERN, "Mcp-Method": "tools/list"}
    for extra, want in (({}, 200), ({"Origin": "https://evil.example"}, 403), ({"Host": f"evil.example:{port}"}, 421)):
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
        connection.request("POST", "/mcp", body, {**base, **extra})
        status = connection.getresponse().status
        connection.close()
        check(status == want, f"{extra or 'local request'}: expected {want}, got {status}")


def test_oversized_body_is_answered():
    # http.client sends the whole body before it reads (#65).
    with open(CONFIG) as f:
        port = json.load(f)["httpPort"]
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=15)
    connection.request("POST", "/mcp", b"x" * (40 << 20), {"Content-Type": "application/json"})
    status = connection.getresponse().status
    connection.close()
    check(status == 400, f"expected 400, got {status}")


def run(test):
    try:
        test()
        return None
    except Exception as error:
        return f"{type(error).__name__} {error}"


def main():
    # Independent and read-only, so they run at the same time.
    tests = [t for n, t in globals().items() if n.startswith("test_")]
    with ThreadPoolExecutor(len(tests)) as pool:
        failures = list(pool.map(run, tests))
    for test, failure in zip(tests, failures):
        print(f"FAIL {test.__name__[5:]}: {failure}" if failure else f"PASS {test.__name__[5:]}")
    return 1 if any(failures) else 0


if __name__ == "__main__":
    sys.exit(main())
