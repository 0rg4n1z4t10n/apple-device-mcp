"""The live QuickTime-route capture, against a stand-in for the Swift helper."""

import io
import os
import sys

import pytest
from PIL import Image

from appletv_mcp import quicktime, server

FAKE = os.path.join(os.path.dirname(__file__), "fake_atv_capture.py")


@pytest.fixture
def fake_helper(monkeypatch, tmp_path):
    wrapper = tmp_path / "atv-capture"
    wrapper.write_text(f"#!/bin/sh\nexec {sys.executable} {FAKE} \"$@\"\n")
    wrapper.chmod(0o755)
    monkeypatch.setenv("APPLETV_MCP_CAPTURE_HELPER", str(wrapper))
    live = quicktime.LiveCapture()
    monkeypatch.setattr(server, "live", live)

    async def no():
        return False

    monkeypatch.setattr(server.devtools, "has_setup", no)
    yield live


async def test_frames_come_from_one_running_capture(fake_helper):
    png1, info1 = await fake_helper.frame()
    pid = fake_helper._proc.pid
    png2, info2 = await fake_helper.frame()
    assert fake_helper._proc.pid == pid
    assert info1["device"] == "Living Room" and info2["age_ms"] == 16
    assert Image.open(io.BytesIO(png1)).getpixel((0, 0)) != Image.open(io.BytesIO(png2)).getpixel((0, 0))
    await fake_helper.close()
    assert not fake_helper.running


async def test_capture_restarts_after_the_helper_dies(fake_helper):
    await fake_helper.frame()
    fake_helper._proc.kill()
    await fake_helper._proc.wait()
    png, _ = await fake_helper.frame()
    assert png.startswith(b"\x89PNG")
    await fake_helper.close()


async def test_screenshot_and_watch_use_quicktime_by_default(fake_helper):
    result = await server.mcp.call_tool("screenshot", {})
    texts = " ".join(getattr(c, "text", "") for c in result.content)
    assert "1920x1080 via QuickTime route" in texts
    result = await server.mcp.call_tool("watch_screen", {"seconds": 1, "fps": 3})
    images = [c for c in result.content if c.type == "image"]
    assert len(images) == 3
    status = await server.mcp.call_tool("capture_status", {})
    assert "Living Room" in " ".join(getattr(c, "text", "") for c in status.content)
    await server.mcp.call_tool("stop_capture", {})
    assert not fake_helper.running
