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
# iPads may have a runtime of their own (iPadOS) in newer Xcodes; it wins over iOS when present.
platforms = {PLATFORM, "visionOS" if PLATFORM == "xrOS" else PLATFORM}
if kind == "iPad":
    platforms.add("iPadOS")
runtimes = [r for r in data["runtimes"] if r.get("isAvailable") and r.get("platform", r["name"].split()[0]) in platforms]
runtimes.sort(key=lambda r: ([int(x) for x in r["version"].split(".")], r.get("platform", r["name"].split()[0]) == "iPadOS"))
if not runtimes:
    print(f"no {PLATFORM} runtime installed", file=sys.stderr)
    sys.exit(2)
# Devices with more than one screen (a foldable such as iPhone Duo) come last: the tests drive one
# screen. The server itself handles them (it picks the primary display).
MULTI = ("Duo", "Fold", "Flip")
def plain_first(items):
    return sorted(items, key=lambda x: any(m in x["name"] for m in MULTI))

errors = []

def device_on(rt):
    """A single-screen device of this kind on the runtime, existing or created; None if it takes none."""
    devices = plain_first([d for d in data["devices"].get(rt["identifier"], []) if d.get("isAvailable") and d["name"].startswith(NAME)])
    if devices and not any(m in devices[0]["name"] for m in MULTI):
        return devices[0]["udid"]
    # Newer runtimes may not list supportedDeviceTypes, and may ship with no devices of a kind,
    # so fall back to every device type of that name, newest first (simctl lists them oldest
    # first, and new runtimes refuse old models as "Incompatible device").
    listed = [t for t in rt.get("supportedDeviceTypes", []) if t["name"].startswith(NAME)]
    every = [t for t in reversed(data.get("devicetypes", [])) if t["name"].startswith(NAME)]
    every.sort(key=lambda t: t.get("minRuntimeVersion", 0), reverse=True)
    rv = rt.get("version", "0").split(".")
    rnum = (int(rv[0]) << 16) | ((int(rv[1]) if len(rv) > 1 else 0) << 8)
    every = [t for t in every if t.get("maxRuntimeVersion", 1 << 30) >= rnum]
    # The runtime's own list first, then every other type of that name (a runtime may list only
    # a two-screen model and still accept a single-screen one); single-screen models first.
    ids = {t["identifier"] for t in listed}
    types = plain_first(listed + [t for t in every if t["identifier"] not in ids])
    for t in types:
        r = subprocess.run(["xcrun", "simctl", "create", f"{t['name']} e2e", t["identifier"], rt["identifier"]],
                           capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            return r.stdout.strip()
        errors.append(f"{rt['identifier']} {t['name']}: {r.stderr.strip()[:120]}")
    return None

# Newest runtime first; Xcode can install two builds of one version, and only one may take this
# kind of device, so each is tried in turn.
udid = None
for rt in reversed(runtimes):
    udid = device_on(rt)
    if udid:
        break
if not udid:
    print(f"no {NAME} simulator could be created on any runtime", file=sys.stderr)
    print("runtimes: " + ", ".join(f"{r['name']} [{r.get('platform', '?')}, {r['identifier']}]" for r in data["runtimes"] if r.get("isAvailable")), file=sys.stderr)
    print("\n".join(errors[-12:]), file=sys.stderr)
    sys.exit(2)
subprocess.run(["xcrun", "simctl", "boot", udid], capture_output=True)
subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], check=True, stdout=subprocess.DEVNULL)
name = next((d["name"] for d in json.loads(simctl("list", "-j", "devices"))["devices"].get(rt["identifier"], []) if d["udid"] == udid), "?")
print(f"{rt['name']}: {name} {udid}", file=sys.stderr)
print(udid)
