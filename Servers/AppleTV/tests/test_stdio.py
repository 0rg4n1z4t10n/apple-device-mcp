"""Start the real executable and speak MCP JSON-RPC to it over stdio, as Claude Code does."""

import json
import os
import shutil
import subprocess
import sys

import pytest


def server_cmd():
    exe = os.environ.get("APPLETV_MCP_EXE")
    if exe:
        return [exe]
    found = shutil.which("appletv-mcp")
    return [found] if found else [sys.executable, "-m", "appletv_mcp"]


def rpc(proc, msg):
    proc.stdin.write(json.dumps(msg) + "\n")
    proc.stdin.flush()
    if "id" not in msg:
        return None
    while True:
        line = proc.stdout.readline()
        assert line, "server closed stdout: " + proc.stderr.read()
        data = json.loads(line)
        if data.get("id") == msg["id"]:
            return data


@pytest.mark.parametrize("version", ["2025-06-18", "2025-11-25"])
def test_handshake_and_tools(version):
    proc = subprocess.Popen(server_cmd(), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, env={**os.environ, "APPLETV_MCP_HOSTS": "127.0.0.1"})
    try:
        init = rpc(proc, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": version, "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}})
        assert init["result"]["serverInfo"]["name"] == "appletv"
        rpc(proc, {"jsonrpc": "2.0", "method": "notifications/initialized"})
        tools = rpc(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        names = {t["name"] for t in tools["result"]["tools"]}
        assert {"press", "screenshot", "type_text", "open_app"} <= names
        bad = rpc(proc, {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                         "params": {"name": "press", "arguments": {"button": "nonsense"}}})
        assert bad["result"]["isError"] is True
    finally:
        proc.stdin.close()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
