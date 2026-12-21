#!/usr/bin/env python3
"""Checks what simctl gives every booted simulator (any of iPhone, iPad, Apple TV, Apple Watch,
Vision Pro), with no WebDriverAgent: screenshots, OCR, apps, links, clipboard, recordings,
details, and clean refusals for input the platform can't take.

    e2e_fleet_simulators.py BINARY
"""
import base64
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mcp_client import Client  # noqa: E402

binary = sys.argv[1]
c = Client([binary, "--no-appletv-helper"])
call, check = c.call, c.check

sims = []
for attempt in range(4):  # CoreSimulator can be slow to answer right after a boot
    r, t, _ = call("list_devices", include_capture=False, fresh=True)
    sims = [d for d in json.loads(t[0]).get("devices", []) if d.get("simulator")] if not r["isError"] else []
    if sims:
        break
platforms = sorted({d["platform"] for d in sims})
print("simulators:", [(d["name"], d["platform"], d.get("osVersion")) for d in sims])
check(len(platforms) >= 1, f"list_devices finds the booted simulators: {platforms}")

for d in sims:
    name, p = d["name"], d["platform"]
    dev = {"device": d["identifier"]}
    r, t, img = call("screenshot", **dev)
    check(not r["isError"] and img and base64.b64decode(img[0]["data"])[:4] == b"\x89PNG", f"{p}: screenshot")
    r, t, _ = call("device_details", **dev)
    check(not r["isError"] and '"simulator"' in t[0], f"{p}: device_details")
    r, t, _ = call("list_apps", **dev)
    apps = json.loads(t[0]) if not r["isError"] else []
    check(len(apps) > 0, f"{p}: list_apps ({len(apps)} apps)")
    settings = next((a for a in apps if a.get("name") == "Settings"), None)
    if settings:
        r, t, img = call("open_app", bundle_id=settings["bundleId"], **dev)
        check(not r["isError"] and img, f"{p}: open Settings ({settings['bundleId']}) with a screenshot")
        r, t, _ = call("read_screen", **dev)
        check(not r["isError"], f"{p}: read_screen")
        r, t, _ = call("close_app", bundle_id=settings["bundleId"], **dev)
        check(not r["isError"], f"{p}: close Settings")
    else:
        print(f"note: {p} lists no app named Settings")
    if p in ("iOS", "iPadOS", "visionOS"):
        r, t, _ = call("clipboard", text=f"hello {p}", **dev)
        r, t, _ = call("clipboard", **dev)
        check(not r["isError"] and f"hello {p}" in t[0], f"{p}: clipboard round trip")
        r, t, _ = call("open_url", url="https://www.apple.com", **dev)
        check(not r["isError"], f"{p}: open a link")
    path = os.path.join(tempfile.mkdtemp(), "rec.mp4")
    r, t, _ = call("record_screen", seconds=3, path=path, **dev)
    check(not r["isError"] and os.path.exists(path) and os.path.getsize(path) > 0, f"{p}: record_screen")
    if p in ("watchOS", "visionOS"):
        r, t, _ = call("tap", x=10, y=10, **dev)
        check(r["isError"], f"{p}: touches are refused with a reason")
        r, t, _ = call("press_button", button="home", **dev)
        check(r["isError"], f"{p}: buttons are refused with a reason (no WebDriverAgent there)")
c.finish()
