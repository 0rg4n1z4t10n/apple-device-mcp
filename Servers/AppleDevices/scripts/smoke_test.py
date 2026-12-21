#!/usr/bin/env python3
"""Runs the built server over stdio like an MCP client would and checks the answers.

    smoke_test.py BINARY

CI machines have no Apple device, so device tools must fail with a clear message, not crash or hang.
With APPLETV_HELPER_EXPECTED=1 the Apple TV helper's tools must be listed too.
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
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "control_status", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "screenshot", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "tap", "arguments": {"x": "oops"}}},
    {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "ui_tree", "arguments": {}}},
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
assert init["serverInfo"]["name"] == "apple-device-mcp", init

tools = {t["name"] for t in responses[2]["result"]["tools"]}
expected = {"list_devices", "device_details", "devicectl", "coredevice_action", "coredevice_feature", "remote",
            "hid_button", "quicktime_capture", "carplay", "control_status", "screenshot", "ui_tree", "tap",
            "tap_element", "tap_text", "swipe", "scroll", "type_text", "home", "open_app", "close_app", "alert",
            "wait_for", "list_apps"}
import os
if os.environ.get("APPLETV_HELPER_EXPECTED") == "1":
    expected |= {"appletv_discover", "appletv_press", "appletv_screenshot", "appletv_pair_start", "appletv_developer_pair_start"}
assert expected <= tools, f"missing tools: {expected - tools}"
print(f"{len(tools)} tools")

status = responses[3]["result"]
print("status without a device:", status["content"][0]["text"][:300])

for i in (4, 6):
    r = responses[i]["result"]
    assert r["isError"], f"{i} should fail without a device: {r}"
    print(f"[{i}] fails cleanly without a device:", r["content"][0]["text"][:300])

bad = responses[5]["result"]
assert bad["isError"], bad
print("bad arguments rejected:", bad["content"][0]["text"])
print("smoke test passed")
