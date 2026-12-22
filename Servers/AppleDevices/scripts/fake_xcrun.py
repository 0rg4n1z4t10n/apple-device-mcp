#!/usr/bin/env python3
"""Stands in for `xcrun` in tests: answers `devicectl` like Xcode 27 would for a set of pretend
real devices (iPhone, iPad, Apple TV, Apple Watch, Vision Pro, HomeView, and an iPhone on
CarPlay), and passes every other xcrun command (simctl, ...) to the real xcrun.

    APPLE_DEVICE_MCP_XCRUN=scripts/fake_xcrun.py apple-device-mcp

Every devicectl call is appended to $FAKE_DEVICECTL_LOG (one JSON array per line).
"""
import base64
import json
import os
import sys
import zlib
import struct

args = sys.argv[1:]
if not args or args[0] != "devicectl":
    os.execv("/usr/bin/xcrun", ["/usr/bin/xcrun"] + args)

args = args[1:]
log = os.environ.get("FAKE_DEVICECTL_LOG")
if log:
    with open(log, "a") as f:
        f.write(json.dumps(args) + "\n")

STATE = os.environ.get("FAKE_DEVICECTL_STATE", "/tmp/fake-devicectl-clipboard.txt")


def device(ident, name, platform, dtype, os_version, caps=()):
    return {
        "identifier": ident,
        "deviceProperties": {"name": name, "osVersionNumber": os_version, "developerModeStatus": "enabled"},
        "hardwareProperties": {"udid": "UDID-" + ident, "platform": platform, "deviceType": dtype, "marketingName": name},
        "connectionProperties": {"tunnelState": "connected", "transportType": "wired", "pairingState": "paired"},
        "capabilities": [{"featureIdentifier": c, "name": c.split(".")[-1]} for c in caps],
    }


HID = ["com.apple.coredevice.feature.remote.hid.button", "com.apple.coredevice.feature.remote.hid.digitizer",
       "com.apple.coredevice.feature.remote.universalhidservice", "com.apple.coredevice.feature.capturescreenshot"]
DEVICES = [
    device("PHONE", "Fake iPhone", "iOS", "iPhone", "27.2", HID),
    device("PAD", "Fake iPad", "iOS", "iPad", "27.2", HID),
    device("TV", "Fake Apple TV", "tvOS", "appleTV", "27.0", HID + ["com.apple.coredevice.feature.remote.hid.tvremote"]),
    device("WATCH", "Fake Watch", "watchOS", "appleWatch", "27.0", HID[:1]),
    device("VISION", "Fake Vision Pro", "xrOS", "realityDevice", "27.0", HID),
    device("HOME", "Fake HomeView", "homeOS", "homeView", "27.2", HID),
]
APPS = [{"bundleIdentifier": "com.apple.Preferences", "name": "Settings", "version": "27", "url": "file:///Applications/Preferences.app/"},
        {"bundleIdentifier": "com.example.Demo", "name": "Demo", "version": "1.0", "url": "file:///private/var/containers/Bundle/Application/X/Demo.app/"}]
DISPLAYS = [{"uniqueID": "MAIN-1", "name": "Built-in", "isMain": True, "width": 1206, "height": 2622},
            {"uniqueID": "CARPLAY-7", "name": "CarPlay", "isMain": False, "width": 1920, "height": 720}]


def png(width=320, height=200):
    raw = b"".join(b"\x00" + b"\x80\x80\xff" * width for _ in range(height))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + \
        chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


def opt(name, default=None):
    return args[args.index(name) + 1] if name in args else default


def finish(result, code=0, text=""):
    out = opt("--json-output")
    if out:
        with open(out, "w") as f:
            json.dump({"info": {"outcome": "success" if code == 0 else "failed"}, "result": result}, f)
    if text:
        sys.stdout.write(text)
    sys.exit(code)


words = [a for a in args if not a.startswith("-")]
if "--help" in args:
    if words == ["device", "capture"]:
        # Named differently from Xcode 27.1's "screenrecording", so the server has to read it here.
        finish(None, 0, "OVERVIEW: Capture.\n\nUSAGE: devicectl device capture <subcommand>\n\nOPTIONS:\n  -h, --help\n\nSUBCOMMANDS:\n  screenshot              Capture a screenshot.\n  screen-recording        Record the screen.\n\n  See 'devicectl help <subcommand>'.\n")
    if "openURL" in words:
        finish(None, 0, "USAGE: devicectl device process openURL --device <d> <url> [--activate] [--display <display>]\n")
    finish(None, 0, "USAGE: devicectl device capture screenshot --device <d> --destination <path> [--display-unique-id <unique-id>]\n")
if words[:2] == ["list", "devices"]:
    finish({"devices": DEVICES})
dev = opt("--device")
known = {d["identifier"] for d in DEVICES}
if words and words[0] == "device" and dev not in known:
    finish(None, 1, "")
cmd = " ".join(words[:3])
if cmd.startswith("device info details"):
    finish({"deviceProperties": next(d for d in DEVICES if d["identifier"] == dev)["deviceProperties"]})
if cmd.startswith("device info displays"):
    finish({"displays": DISPLAYS if dev == "PHONE" else DISPLAYS[:1]})
if cmd.startswith("device info apps"):
    finish({"apps": APPS})
if cmd.startswith("device info processes"):
    finish({"runningProcesses": [{"processIdentifier": 42, "executable": "file:///private/var/containers/Bundle/Application/X/Demo.app/Demo"},
                                 {"processIdentifier": 77, "executable": "file:///usr/libexec/SidecarRelay"}]})
if cmd.startswith("device info ddiServices"):
    finish({"services": ["com.apple.coredevice.screencaptureservice", "com.apple.coredevice.hid.indigo"]})
if cmd.startswith("device capture screenshot"):
    with open(opt("--destination"), "wb") as f:
        f.write(png())
    finish({})
if cmd.startswith("device capture screenrecording"):
    finish(None, 1, "Error: Unknown option '--device'\n")
if cmd.startswith("device capture screen-recording"):
    with open(opt("--destination"), "wb") as f:
        f.write(b"\x00\x00\x00\x18ftypmp42fake recording")
    finish({})
if cmd.startswith("device process openURL") or cmd.startswith("device process launch") or cmd.startswith("device process terminate"):
    finish({})
if cmd.startswith("device pasteboard copy"):
    with open(STATE, "w") as f:
        f.write(sys.stdin.read())
    finish({})
if cmd.startswith("device pasteboard paste"):
    text = open(STATE).read() if os.path.exists(STATE) else ""
    finish({}, 0, text)
if words[:2] == ["manage", "pair"] or words[:2] == ["manage", "unpair"]:
    finish({})
finish(None, 1, "fake devicectl: unsupported command " + " ".join(args))
