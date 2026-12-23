#!/usr/bin/env python3
"""Drives every real-device route of the server against a stand-in devicectl (fake_xcrun.py)
that pretends an iPhone, iPad, Apple TV, Apple Watch, Vision Pro, HomeView and a CarPlay display
are connected. Checks routing, the devicectl commands sent, and that what needs real hardware
(Device Hub input) fails cleanly instead of crashing or hanging.

    e2e_fake_devicehub.py BINARY
"""
import base64
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mcp_client import Client  # noqa: E402

binary = sys.argv[1]
tmp = tempfile.mkdtemp()
log = os.path.join(tmp, "devicectl.log")
env = dict(os.environ, APPLE_DEVICE_MCP_XCRUN=os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_xcrun.py"),
           APPLE_DEVICE_MCP_SIMULATORS="off", FAKE_DEVICECTL_LOG=log, FAKE_DEVICECTL_STATE=os.path.join(tmp, "clip"),
           APPLE_DEVICE_MCP_DATA=os.path.join(tmp, "data"))
c = Client([binary], env=env)


def logged():
    with open(log) as f:
        return [json.loads(l) for l in f if l.strip()]


def sent(*words):
    return any(all(w in call for w in words) for call in logged())


r, t, _ = c.call("list_devices", include_capture=False)
devs = json.loads(t[0])["devices"] if not r["isError"] else []
platforms = sorted(d["platform"] for d in devs)
c.check(platforms == sorted(["iOS", "iPadOS", "tvOS", "watchOS", "visionOS", "HomeView"]), f"list_devices sees every platform: {platforms}")

for name in ["Fake iPhone", "Fake iPad", "Fake Apple TV", "Fake Watch", "Fake Vision Pro", "Fake HomeView"]:
    r, t, _ = c.call("device_details", device=name)
    c.check(not r["isError"] and "features" in t[0], f"device_details {name}")
    r, t, img = c.call("screenshot", device=name)
    ok = bool(img) and not r["isError"] and base64.b64decode(img[0]["data"])[:4] == b"\x89PNG"
    c.check(ok, f"screenshot {name} through Device Hub capture")
    r, t, _ = c.call("self_check", device=name)
    c.check(not r["isError"], f"self_check {name}")

r, t, _ = c.call("read_screen", device="Fake Watch")
c.check(not r["isError"] and '"text"' in t[0], "read_screen on a watch (OCR of the Device Hub screenshot)")

r, t, _ = c.call("record_screen", device="Fake Apple TV", seconds=2, path=os.path.join(tmp, "tv.mp4"))
c.check(not r["isError"] and os.path.exists(os.path.join(tmp, "tv.mp4")), "record_screen on Apple TV")
c.check(sent("screen-recording", "--duration", "2"), "record_screen uses the capture command this Xcode names, with --duration")

r, t, _ = c.call("carplay", device="Fake iPhone")
c.check(not r["isError"] and "CARPLAY-7" in t[0], "carplay lists the CarPlay display")
r, t, img = c.call("carplay", device="Fake iPhone", action="screenshot")
c.check(bool(img) and sent("screenshot", "--display-unique-id", "CARPLAY-7"), "carplay screenshot of the CarPlay display")
r, t, _ = c.call("carplay", device="Fake iPhone", action="open_url", url="maps://")
c.check(not r["isError"] and sent("openURL", "--display", "CARPLAY-7", "maps://"), "carplay open_url on the CarPlay display")

r, t, _ = c.call("open_url", device="Fake Watch", url="https://example.com")
c.check(not r["isError"] and sent("openURL", "WATCH", "https://example.com"), "open_url on a watch")
r, t, _ = c.call("clipboard", device="Fake Vision Pro", text="hello vision")
r, t, _ = c.call("clipboard", device="Fake Vision Pro")
c.check(not r["isError"] and "hello vision" in t[0], "clipboard round trip on Vision Pro")
r, t, _ = c.call("list_apps", device="Fake Apple TV")
c.check(not r["isError"] and "com.apple.Preferences" in t[0], "list_apps on Apple TV")
r, t, _ = c.call("open_app", device="Fake Watch", name="Settings")
c.check(not r["isError"] and sent("launch", "WATCH", "com.apple.Preferences"), "open_app by name on a watch")
r, t, _ = c.call("close_app", device="Fake iPad", bundle_id="com.example.Demo")
c.check(not r["isError"] and sent("terminate", "PAD", "--pid", "42"), "close_app on iPad finds the process")
r, t, _ = c.call("open_app", device="Fake iPhone", bundle_id="com.example.Demo")
c.check(not r["isError"] and sent("launch", "PHONE", "com.example.Demo"), "open_app on iPhone through devicectl when no input route answers")
r, t, _ = c.call("devicectl", device="Fake Watch", args=["device", "info", "processes"])
c.check(not r["isError"] and "runningProcesses" in t[0] and sent("processes", "--device", "WATCH"), "devicectl passthrough adds --device")
r, t, _ = c.call("developer_disk_image", device="Fake Apple TV")
c.check(not r["isError"] and "screencaptureservice" in t[0], "developer_disk_image")
r, t, _ = c.call("pair_device", device="Fake Vision Pro")
c.check(not r["isError"] and sent("manage", "pair", "VISION"), "pair_device")

# Device Hub input needs a real device: these must fail cleanly, with the reason.
for name, args in [("swipe", dict(device="Fake Watch", from_x=1, from_y=1, to_x=2, to_y=2)),
                   ("remote", dict(device="Fake Apple TV", buttons=["select"])),
                   ("hid_button", dict(device="Fake Watch", usage_page=12, usage_code=64)),
                   ("crown", dict(device="Fake Watch")),
                   ("crown", dict(device="Fake Watch", action="turn")),
                   ("type_text", dict(device="Fake Vision Pro", text="hi")),
                   ("tap", dict(device="Fake HomeView", x=10, y=10))]:
    r, t, _ = c.call(name, **args)
    c.check(r["isError"] and t and len(t[0]) > 10, f"{name} without a real device fails with a reason")

r, t, _ = c.call("list_devices", include_capture=False)
c.check(not r["isError"], "server still answers after the failures")
# Two devices paired: an Apple TV tool never acts on the iPhone, and takes list_devices ids.
if "appletv_status" in {x["name"] for x in c.rpc("tools/list")["result"]["tools"]}:
    r, t, _ = c.call("appletv_status", device="PHONE")
    c.check(r["isError"] and "not an Apple TV" in " ".join(t), "appletv_* refuses a device that isn't an Apple TV")
    r, t, _ = c.call("appletv_status", device="TV")
    c.check("PHONE" not in " ".join(t) and "identified as 'TV'" not in " ".join(t), "appletv_* turns a list_devices identifier into the Apple TV's name")
else:
    print("SKIP appletv_* checks: the Apple TV helper doesn't run on this Mac's processor")
r, t, _ = c.call("active_app", device="Fake Apple TV")
c.check(not r["isError"] and '"frontmost"' in t[0], "active_app on Apple TV says which app is in front, or that it can't tell")

r, t, _ = c.call("sidecar", action="recover", device="Fake iPad")
c.check(not r["isError"] and sent("process", "terminate", "PAD", "77"), "sidecar recover quits the iPad's SidecarRelay through Device Hub")
r, t, _ = c.call("sidecar", action="recover", device="Fake iPhone")
c.check(r["isError"], "sidecar recover refuses a device that isn't an iPad")
r, t, _ = c.call("sidecar", action="list")
c.check(not r["isError"] and '"available"' in t[0], "sidecar list answers (no iPad nearby on CI)")
r, t, _ = c.call("list_devices", include_capture=False)
c.check(not r["isError"], "the server answers after the Sidecar calls")

r, t, _ = c.call("camera", action="list")
c.check(not r["isError"] and '"devices"' in t[0], "camera list runs the installed Continuity Camera app (no iPhone nearby on CI)")
r, t, _ = c.call("quicktime_capture", action="list")
c.check(not r["isError"] and "Camera" not in " ".join(t), "QuickTime capture never lists a camera")

c.finish()
