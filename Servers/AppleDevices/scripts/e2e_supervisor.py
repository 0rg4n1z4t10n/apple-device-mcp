#!/usr/bin/env python3
"""Checks that the server Claude Code talks to stays up when a device call fails or the worker
that runs device calls crashes: the call gets an error, the next call works, and the log in the
state folder records what happened.

    e2e_supervisor.py BINARY
"""
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mcp_client import Client  # noqa: E402

binary = sys.argv[1]
tmp = tempfile.mkdtemp()
data = os.path.join(tmp, "data")
env = dict(os.environ, APPLE_DEVICE_MCP_XCRUN=os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake_xcrun.py"),
           APPLE_DEVICE_MCP_SIMULATORS="off", FAKE_DEVICECTL_LOG=os.path.join(tmp, "devicectl.log"),
           FAKE_DEVICECTL_STATE=os.path.join(tmp, "clip"), APPLE_DEVICE_MCP_DATA=data,
           APPLE_DEVICE_MCP_TEST_CRASH="1", APPLE_DEVICE_MCP_APPLETV_HELPER="off")
c = Client([binary], env=env)

tools = [t["name"] for t in c.rpc("tools/list")["result"]["tools"]]
c.check("list_devices" in tools and "debug_crash" in tools, f"tools come from the worker ({len(tools)} tools)")

r, t, _ = c.call("open_app", device="Fake Watch", name="No Such App Anywhere")
c.check(r["isError"], "a failing device call returns an error")
r, t, _ = c.call("list_devices", include_capture=False)
c.check(not r["isError"] and len(json.loads(t[0])["devices"]) >= 6, "the server answers after a failing call")

r, t, _ = c.call("debug_crash")
text = " ".join(t)
c.check(r["isError"] and "stopped while running debug_crash" in text and "still running" in text,
        "a worker crash comes back as an error, not a closed connection")
c.check(c.proc.poll() is None, "the server process is still running after the worker crashed")

r, t, _ = c.call("list_devices", include_capture=False)
c.check(not r["isError"] and len(json.loads(t[0])["devices"]) >= 6, "the next call starts a new worker and works")
r, t, _ = c.call("open_url", device="Fake Watch", url="https://example.com")
c.check(not r["isError"], "device calls work again after the restart")

tools2 = [t["name"] for t in c.rpc("tools/list")["result"]["tools"]]
c.check(tools2 == tools, "the tool list is the same after the restart")

log = os.path.join(data, "logs", "server.log")
content = open(log).read() if os.path.exists(log) else ""
c.check("call debug_crash" in content and "worker stopped" in content, f"the log records the crash ({log})")
c.finish()
