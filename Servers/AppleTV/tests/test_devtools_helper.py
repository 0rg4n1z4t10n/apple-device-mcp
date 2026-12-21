"""The GPL helper runs as its own process; the MCP server never imports pymobiledevice3."""

import subprocess
import sys

from appletv_mcp.devtools import DevTools, DevToolsError, helper_command


def test_server_process_does_not_load_pymobiledevice3():
    code = "import sys, appletv_mcp.server; print('pymobiledevice3' in sys.modules)"
    out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True)
    assert out.stdout.strip() == "False"


async def test_helper_roundtrip(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))  # no pairing records
    monkeypatch.setenv("APPLETV_MCP_TUNNEL", "userspace")
    dt = DevTools()
    try:
        assert await dt.call("ping", timeout=60) == "pong"
        st = await dt.status()
        assert st["connected"] is False
        assert st["pymobiledevice3_pairings"] == []
        probe = await dt.probe()
        assert probe["steps"][0]["step"] == "tunnel" and probe["steps"][0]["ok"] is False
        assert "developer pairing" in probe["steps"][0]["detail"].lower()
        try:
            await dt.screenshot()
            raise AssertionError("screenshot should fail without a pairing")
        except DevToolsError as e:
            assert "developer pairing" in str(e).lower()
    finally:
        await dt.close()


def test_helper_command_points_somewhere():
    assert helper_command()
