"""Smoke test over the tunnel: the Mac's apple-device-mcp, reached through `apple-device-tunnel mcp`.

Read-only: lists devices and tools, takes one screenshot per device, and prints what came back.
Run anywhere the tunnel client is configured (APPLE_DEVICE_TUNNEL_* or a GitHub Actions job).
"""
import json
import os
import shutil
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "Servers", "AppleDevices", "scripts"))
from mcp_client import Client  # noqa: E402

binary = os.environ.get("APPLE_DEVICE_TUNNEL_BIN") or shutil.which("apple-device-tunnel") or "apple-device-tunnel"
c = Client([binary, "mcp"])
tools = [t["name"] for t in c.rpc("tools/list")["result"]["tools"]]
print(f"{len(tools)} tools over the tunnel")
assert "list_devices" in tools, tools
r, texts, _ = c.call("list_devices")
assert not r["isError"], texts
names = []
for t in texts:
    try:
        data = json.loads(t)
    except ValueError:
        continue
    for d in data.get("devices", data if isinstance(data, list) else []):
        if isinstance(d, dict) and d.get("name") and not d.get("isSimulator"):
            names.append(d["name"])
print("devices:", names)
shots = 0
for n in names:
    r, texts, images = c.call("screenshot", device=n)
    shots += bool(images)
print(f"{shots} of {len(names)} devices returned a screenshot")
sys.exit(0 if names else 1)
