#!/usr/bin/env python3
"""Runs the built server over stdio like an MCP client would and checks the answers.

    smoke_test.py BINARY

CI machines have no iPhone, so device tools must fail with a clear message, not crash or hang.
The simulator end-to-end test (e2e_simulator.py) covers real control.
"""
import json
import subprocess
import sys

binary = sys.argv[1]
requests = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize",
     "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "iphone_status", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "iphone_screenshot", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "iphone_tap", "arguments": {"x": "oops"}}},
    {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "iphone_ui_tree", "arguments": {}}},
]
stdin = "".join(json.dumps(r) + "\n" for r in requests)
proc = subprocess.run([binary], input=stdin, capture_output=True, text=True, timeout=300)
print("stderr:", proc.stderr.strip()[:2000])
assert proc.returncode == 0, f"exit code {proc.returncode}"

responses = {}
for line in proc.stdout.splitlines():
    msg = json.loads(line)  # every stdout line must be JSON
    responses[msg["id"]] = msg
assert set(responses) == set(range(1, 7)), f"missing responses: {sorted(responses)}"

init = responses[1]["result"]
assert init["protocolVersion"] == "2025-06-18", init
assert init["serverInfo"]["name"] == "iphone-mcp", init

tools = {t["name"] for t in responses[2]["result"]["tools"]}
expected = {"iphone_status", "iphone_screenshot", "iphone_ui_tree", "iphone_tap", "iphone_tap_element",
            "iphone_tap_text", "iphone_swipe", "iphone_scroll", "iphone_type_text", "iphone_home",
            "iphone_open_app", "iphone_close_app", "iphone_alert", "iphone_wait_for", "iphone_list_apps"}
assert expected <= tools, f"missing tools: {expected - tools}"
print(f"{len(tools)} tools")

status = responses[3]["result"]
assert not status["isError"], status
print("status:", status["content"][0]["text"])

for i in (4, 6):
    r = responses[i]["result"]
    assert r["isError"], f"{i} should fail without an iPhone: {r}"
    print(f"[{i}] fails cleanly without an iPhone:", r["content"][0]["text"][:300])

bad = responses[5]["result"]
assert bad["isError"], bad
print("bad arguments rejected:", bad["content"][0]["text"])
print("smoke test passed")
