#!/usr/bin/env python3
"""Boots a simulator of one kind on the newest runtime installed and prints its UDID.

    boot_simulator.py iPhone|iPad|AppleTV|Watch|Vision

Creates the device if the runtime has none. Exits 2 when no runtime for the platform is installed.
"""
import json
import subprocess
import sys

kind = sys.argv[1]
PLATFORM = {"iPhone": "iOS", "iPad": "iOS", "AppleTV": "tvOS", "Watch": "watchOS", "Vision": "xrOS"}[kind]
NAME = {"iPhone": "iPhone", "iPad": "iPad", "AppleTV": "Apple TV", "Watch": "Apple Watch", "Vision": "Apple Vision"}[kind]


def simctl(*args):
    return subprocess.run(["xcrun", "simctl", *args], capture_output=True, text=True, check=True).stdout


data = json.loads(simctl("list", "-j"))
runtimes = [r for r in data["runtimes"] if r.get("isAvailable") and r.get("platform", r["name"].split()[0]) in (PLATFORM, "visionOS" if PLATFORM == "xrOS" else PLATFORM)]
runtimes.sort(key=lambda r: [int(x) for x in r["version"].split(".")])
if not runtimes:
    print(f"no {PLATFORM} runtime installed", file=sys.stderr)
    sys.exit(2)
rt = runtimes[-1]
# Devices with more than one screen (a foldable such as iPhone Duo) come last: the tests drive one
# screen. The server itself handles them (it picks the primary display).
MULTI = ("Duo", "Fold", "Flip")
def plain_first(items):
    return sorted(items, key=lambda x: any(m in x["name"] for m in MULTI))
devices = plain_first([d for d in data["devices"].get(rt["identifier"], []) if d.get("isAvailable") and d["name"].startswith(NAME)])
if devices and not any(m in devices[0]["name"] for m in MULTI):
    udid = devices[0]["udid"]
else:
    types = plain_first([t for t in rt.get("supportedDeviceTypes", []) if t["name"].startswith(NAME)])
    if not types:
        print(f"no {NAME} device type for {rt['name']}", file=sys.stderr)
        sys.exit(2)
    udid = simctl("create", f"{types[0]['name']} e2e", types[0]["identifier"], rt["identifier"]).strip()
subprocess.run(["xcrun", "simctl", "boot", udid], capture_output=True)
subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True, stdout=subprocess.DEVNULL)
print(f"{rt['name']}: {udid}", file=sys.stderr)
print(udid)
