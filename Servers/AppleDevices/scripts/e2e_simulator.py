#!/usr/bin/env python3
"""Drives an iPhone or iPad Simulator end to end through the server: the simulator is found as a
device (simctl), and touches, the element tree and alerts go through WebDriverAgent running in it.

    e2e_simulator.py BINARY WDA_URL [DEVICE_NAME]

Everything goes through MCP tool calls, the same way an agent uses the server.
"""
import base64
import json
import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mcp_client import Client  # noqa: E402

binary, wda_url = sys.argv[1], sys.argv[2]
device = sys.argv[3] if len(sys.argv) > 3 else None
c = Client([binary, "--wda-url", wda_url, "--no-appletv-helper"])
call, check = c.call, c.check
dev = {"device": device} if device else {}

r, t, _ = call("list_devices", include_capture=False)
sims = [d for d in json.loads(t[0]).get("devices", []) if d.get("simulator")] if not r["isError"] else []
check(len(sims) >= 1, f"list_devices finds the booted simulator: {[d['name'] for d in sims]}")

r, t, _ = call("control_status", **dev)
check(not r["isError"] and "webDriverAgent" in t[0], "control_status reports the simulator routes")

r, t, _ = call("home", **dev)
check(not r["isError"], "home")

r, t, img = call("screenshot", **dev)
check(not r["isError"] and img and base64.b64decode(img[0]["data"])[:4] == b"\x89PNG", "screenshot is a PNG")

r, t, _ = call("ui_tree", **dev)
check(not r["isError"] and '"elements"' in t[0], "UI tree lists elements")

r, t, _ = call("list_apps", filter="Settings", **dev)
check(not r["isError"] and "com.apple.Preferences" in t[0], "list_apps through simctl")


def open_general():
    """Opens Settings > General. Settings can show a sheet or still be loading when the first
    tap lands, so start Settings fresh and tap the row again if General doesn't open."""
    for attempt in range(3):
        call("close_app", bundle_id="com.apple.Preferences", **dev)
        r, t, img = call("open_app", bundle_id="com.apple.Preferences", **dev)
        if attempt == 0:
            check(not r["isError"] and img, "open Settings by bundle id, with a screenshot")
        r, t, _ = call("wait_for", text="General", timeout=30, **dev)
        if attempt == 0:
            check(not r["isError"], "Settings shows General")
        call("wait_for", until="settles", timeout=10, **dev)
        if attempt == 0:
            r, t, _ = call("active_app", **dev)
            check("com.apple.Preferences" in " ".join(t), "Settings is the frontmost app")
        # A sheet (sign-in prompts and the like) can cover the list; dismiss it if there is one.
        call("alert", action="dismiss", **dev)
        r, t, _ = call("tap_element", text="General", type="Cell", **dev)
        if r["isError"]:
            r, t, _ = call("tap_element", text="General", **dev)
        if attempt == 0:
            check(not r["isError"], "tap the General row by its label")
        r, t, _ = call("wait_for", text="About", timeout=20, **dev)
        if not r["isError"]:
            return True
        r, t, _ = call("ui_tree", **dev)
        print(f"note: General didn't open on attempt {attempt + 1}; on screen: {t[0][:800] if t else ''}")
    return False


check(open_general(), "General opens (About is visible)")

r, t, img = call("scroll", direction="down", screenshot_after=True, **dev)
check(not r["isError"] and img, "scroll down with a screenshot after")

r, t, _ = call("read_screen", **dev)
check(not r["isError"] and "items" in t[0], "OCR reads the screen")

# Typing: Settings' search field.
call("close_app", bundle_id="com.apple.Preferences", **dev)
call("open_app", bundle_id="com.apple.Preferences", **dev)
call("wait_for", text="General", timeout=30, **dev)
r, t, _ = call("tap_element", text="Search", type="SearchField", **dev)
if not r["isError"]:
    time.sleep(1)
    r, t, _ = call("type_text", text="Wallpaper", **dev)
    check(not r["isError"], "type into the search field")
    r, t, _ = call("ui_tree", filter="Wallpaper", **dev)
    check("Wallpaper" in t[0] and '"elements":[]' not in t[0], "typed text reached the field")
else:
    print("note: no search field found; typing not checked")

r, t, _ = call("close_app", bundle_id="com.apple.Preferences", **dev)
check(not r["isError"], "quit Settings")

r, t, _ = call("open_url", url="https://www.apple.com", **dev)
check(not r["isError"], "open a link (simctl openurl)")
call("close_app", bundle_id="com.apple.mobilesafari", **dev)

r, t, _ = call("clipboard", text="apple-device-mcp e2e", **dev)
r, t, _ = call("clipboard", **dev)
check(not r["isError"] and "apple-device-mcp e2e" in t[0], "clipboard round trip")

path = os.path.join(tempfile.mkdtemp(), "sim.mp4")
r, t, _ = call("record_screen", seconds=3, path=path, **dev)
check(not r["isError"] and os.path.getsize(path) > 1000, "record_screen saves a video")

r, t, _ = call("device_details", **dev)
check(not r["isError"] and '"simulator"' in t[0], "device_details for a simulator")

r, t, _ = call("press_button", button="home", **dev)
check(not r["isError"], "press the Home button")

r, t, _ = call("alert", **dev)
check(not r["isError"], "read alerts")

r, t, _ = call("tap", x=10000, y=10, **dev)
check(r["isError"], "taps outside the screen are refused")

c.finish()
