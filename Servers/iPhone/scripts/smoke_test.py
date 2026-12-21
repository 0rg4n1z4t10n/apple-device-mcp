#!/usr/bin/env python3
"""Runs the built server over stdio like an MCP client would and checks the answers.

    smoke_test.py BINARY [--screenshot OUT.png]

The screenshot attempt is informational: CI machines have no paired iPhone, so an error
message (not a crash or hang) is the expected outcome there.
"""
import base64
import json
import subprocess
import sys

binary = sys.argv[1]
shot_path = sys.argv[sys.argv.index("--screenshot") + 1] if "--screenshot" in sys.argv else None

requests = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize",
     "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "1"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "iphone_status", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "iphone_screenshot", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "iphone_tap", "arguments": {"x": "oops"}}},
    {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "iphone_read_screen", "arguments": {}}},
    # On a CI machine iPhone Mirroring shows a sign-in screen with a Connect button. Tapping it
    # and reading the screen again shows whether synthetic clicks reach the window.
    {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "iphone_tap_text", "arguments": {"text": "Connect"}}},
    {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "iphone_wait", "arguments": {"seconds": 3}}},
    {"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "iphone_read_screen", "arguments": {}}},
]
stdin = "".join(json.dumps(r) + "\n" for r in requests)
proc = subprocess.run([binary, "--backend", "mirroring"], input=stdin, capture_output=True, text=True, timeout=180)
print("stderr:", proc.stderr.strip()[:2000])
assert proc.returncode == 0, f"exit code {proc.returncode}"

responses = {}
for line in proc.stdout.splitlines():
    msg = json.loads(line)  # every stdout line must be JSON
    responses[msg["id"]] = msg
assert set(responses) == set(range(1, 10)), f"missing responses: {sorted(responses)}"

init = responses[1]["result"]
assert init["protocolVersion"] == "2025-06-18", init
assert init["serverInfo"]["name"] == "iphone-mcp", init

tools = {t["name"] for t in responses[2]["result"]["tools"]}
expected = {"iphone_status", "iphone_screenshot", "iphone_read_screen", "iphone_tap", "iphone_tap_text",
            "iphone_swipe", "iphone_scroll", "iphone_type_text", "iphone_press_key", "iphone_home",
            "iphone_open_app", "iphone_list_apps"}
assert expected <= tools, f"missing tools: {expected - tools}"
print(f"{len(tools)} tools")

status = responses[3]["result"]
assert not status["isError"], status
print("status:", status["content"][0]["text"])

shot = responses[4]["result"]
if shot["isError"]:
    print("screenshot (expected to fail without an iPhone):", shot["content"][0]["text"])
else:
    img = next(c for c in shot["content"] if c["type"] == "image")
    data = base64.b64decode(img["data"])
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    print("screenshot captured:", len(data), "bytes;", shot["content"][-1]["text"])
    if shot_path:
        open(shot_path, "wb").write(data)

bad = responses[5]["result"]
assert bad["isError"], bad
print("bad arguments rejected:", bad["content"][0]["text"])
ocr = responses[6]["result"]
print("read_screen:", ocr["content"][-1]["text"][:3000])
if not shot["isError"]:
    assert not ocr["isError"], ocr
for i in (7, 9):
    r = responses[i]["result"]
    print(f"[{i}]", "error:" if r["isError"] else "ok:", r["content"][-1]["text"][:2000])
print("smoke test passed")
