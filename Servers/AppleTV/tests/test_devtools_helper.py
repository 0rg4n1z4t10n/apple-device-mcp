"""The helper that includes pymobiledevice3 runs as its own process; the MCP server never imports it."""

import os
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


def test_state_lives_in_the_servers_own_folder(tmp_path):
    """Pairings and caches go under apple-device-mcp's folder, not ~/.pymobiledevice3 or ~/.pyatv.conf."""
    code = (
        "import atv_devtools.core, pymobiledevice3.common as c; print(c.get_home_folder());"
        "from appletv_mcp.remote import default_storage_path; print(default_storage_path())"
    )
    env = dict(os.environ, APPLE_DEVICE_MCP_DATA=str(tmp_path))
    out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, env=env, check=True).stdout.split("\n")
    assert out[0] == str(tmp_path / "appletv" / "pymobiledevice3"), out
    assert out[1] == str(tmp_path / "appletv" / "pyatv.conf"), out
