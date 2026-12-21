#!/usr/bin/env python3
"""Drives an iOS Simulator through the server and WebDriverAgent, end to end.

    e2e_simulator.py BINARY WDA_URL

Everything goes through MCP tool calls, the same way an agent uses the server.
"""
import base64
import json
import subprocess
import sys
import time

binary, wda_url = sys.argv[1], sys.argv[2]
proc = subprocess.Popen([binary, "--backend", "wda", "--wda-url", wda_url, "--no-appletv-helper"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        stderr=sys.stderr, text=True, bufsize=1)
next_id = 0
failures = []


def rpc(method, params=None):
    global next_id
    next_id += 1
    proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": next_id, "method": method, "params": params or {}}) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    assert line, "server closed stdout"
    msg = json.loads(line)
    assert msg["id"] == next_id, msg
    return msg


RENAMED = {"iphone_status": "control_status", "iphone_setup": "phone_setup"}


def call(name, **args):
    # The unified server's names drop the iphone_ prefix.
    name = RENAMED.get(name, name.removeprefix("iphone_"))
    t = time.time()
    r = rpc("tools/call", {"name": name, "arguments": args})["result"]
    texts = [c["text"] for c in r["content"] if c["type"] == "text"]
    images = [c for c in r["content"] if c["type"] == "image"]
    print(f"--> {name} {json.dumps(args)} ({time.time() - t:.1f}s) {'ERROR ' if r['isError'] else ''}"
          f"{' | '.join(texts)[:600]}{' [+image]' if images else ''}", flush=True)
    return r, texts, images


def check(cond, what):
    print(("PASS " if cond else "FAIL ") + what, flush=True)
    if not cond:
        failures.append(what)


rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "e2e", "version": "1"}})

r, t, _ = call("iphone_status")
check('"reachable" : true' in t[0], "WebDriverAgent is reachable")

r, t, _ = call("iphone_home")
check(not r["isError"], "home")

r, t, img = call("iphone_screenshot")
check(not r["isError"] and img and base64.b64decode(img[0]["data"])[:4] == b"\x89PNG", "screenshot is a PNG")

r, t, _ = call("iphone_ui_tree")
check(not r["isError"] and '"elements"' in t[0], "UI tree lists elements")

r, t, img = call("iphone_open_app", bundle_id="com.apple.Preferences")
check(not r["isError"] and img, "open Settings by bundle id, with a screenshot")

r, t, _ = call("iphone_wait_for", text="General", timeout=30)
check(not r["isError"], "Settings shows General")

r, t, _ = call("iphone_active_app")
check("com.apple.Preferences" in " ".join(t), "Settings is the frontmost app")

r, t, _ = call("iphone_tap_element", text="General")
check(not r["isError"], "tap the General row by its label")

r, t, _ = call("iphone_wait_for", text="About", timeout=20)
if r["isError"]:
    # A slow simulator can drop the first tap while Settings is still loading, or "General"
    # can match a label that isn't the row; tap the row itself once more.
    print("note: General didn't open on the first tap; tapping the General cell again")
    call("iphone_tap_element", text="General", type="Cell")
    r, t, _ = call("iphone_wait_for", text="About", timeout=20)
check(not r["isError"], "General opens (About is visible)")

r, t, img = call("iphone_scroll", direction="down", screenshot_after=True)
check(not r["isError"] and img, "scroll down with a screenshot after")

r, t, _ = call("iphone_read_screen")
check(not r["isError"] and "items" in t[0], "OCR reads the screen")

# Typing: Settings' search field.
call("iphone_close_app", bundle_id="com.apple.Preferences")
call("iphone_open_app", bundle_id="com.apple.Preferences")
call("iphone_wait_for", text="General", timeout=30)
r, t, _ = call("iphone_tap_element", text="Search", type="SearchField")
if not r["isError"]:
    time.sleep(1)
    r, t, _ = call("iphone_type_text", text="Wallpaper")
    check(not r["isError"], "type into the search field")
    r, t, _ = call("iphone_ui_tree", filter="Wallpaper")
    check("Wallpaper" in t[0] and '"elements":[]' not in t[0], "typed text reached the field")
else:
    print("note: no search field found; typing not checked")

r, t, _ = call("iphone_close_app", bundle_id="com.apple.Preferences")
check(not r["isError"], "quit Settings")

r, t, _ = call("iphone_press_button", button="home")
check(not r["isError"], "press the Home button")

r, t, _ = call("iphone_alert")
check(not r["isError"], "read alerts")

r, t, _ = call("iphone_tap", x=10000, y=10)
check(r["isError"], "taps outside the screen are refused")

proc.stdin.close()
proc.wait(timeout=30)
if failures:
    print("FAILED:", failures)
    sys.exit(1)
print("end-to-end test passed")
