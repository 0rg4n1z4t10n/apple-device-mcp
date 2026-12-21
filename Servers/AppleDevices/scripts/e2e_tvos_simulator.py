#!/usr/bin/env python3
"""Drives an Apple TV Simulator through the server: found through simctl, Siri Remote buttons and
the focus-based element tree through WebDriverAgent's tvOS runner in the simulator.

    e2e_tvos_simulator.py BINARY WDA_URL
"""
import base64
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mcp_client import Client  # noqa: E402

binary, wda_url = sys.argv[1], sys.argv[2]
c = Client([binary, "--wda-url", wda_url, "--no-appletv-helper"])
call, check = c.call, c.check

r, t, _ = call("list_devices", include_capture=False)
tvs = [d for d in json.loads(t[0]).get("devices", []) if d.get("platform") == "tvOS"] if not r["isError"] else []
check(len(tvs) == 1 and tvs[0].get("simulator"), "list_devices finds the Apple TV simulator")
dev = {"device": tvs[0]["name"]} if tvs else {}

r, t, img = call("screenshot", **dev)
check(not r["isError"] and img and base64.b64decode(img[0]["data"])[:4] == b"\x89PNG", "screenshot of the Apple TV")

r, t, _ = call("list_apps", **dev)
check(not r["isError"] and "com.apple.TVSettings" in t[0], "list_apps finds Settings")

r, t, img = call("open_app", name="Settings", **dev)
check(not r["isError"] and img, "open Settings by name, with a screenshot")

r, t, _ = call("wait_for", text="General", timeout=30, **dev)
check(not r["isError"] and '"found":true' in t[-1].replace(" ", ""), "Settings shows General (OCR)")

r, t, _ = call("remote", buttons=["down", "down", "up"], **dev)
check(not r["isError"], "move focus with the Siri Remote d-pad")

r, t, _ = call("ui_tree", **dev)
check(not r["isError"] and '"elements"' in t[0], "element tree through WebDriverAgent's tvOS runner")

r, t, img = call("remote", buttons=["select"], screenshot_after=True, **dev)
check(not r["isError"] and img, "select, with a screenshot after")

r, t, _ = call("remote", buttons=["menu"], **dev)
check(not r["isError"], "menu goes back")

r, t, _ = call("press_button", button="home", **dev)
check(not r["isError"], "TV button goes home")

r, t, _ = call("remote", buttons=["select"], action="hold", **dev)
check(not r["isError"], "hold select")
call("remote", buttons=["menu"], **dev)

path = os.path.join(tempfile.mkdtemp(), "tv.mp4")
r, t, _ = call("record_screen", seconds=3, path=path, **dev)
check(not r["isError"] and os.path.getsize(path) > 1000, "record_screen on the Apple TV")

r, t, _ = call("swipe", from_x=1, from_y=1, to_x=2, to_y=2, **dev)
check(r["isError"], "touch gestures are refused on an Apple TV")

r, t, _ = call("remote", buttons=["laser"], **dev)
check(r["isError"], "unknown buttons are refused")
c.finish()
