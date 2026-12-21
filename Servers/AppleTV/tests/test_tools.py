"""Drive the MCP tools against a fake Apple TV, without a network."""

import io
from types import SimpleNamespace

import pytest
from PIL import Image
from pyatv import const

from appletv_mcp import server


class FakeRC:
    def __init__(self, log):
        self.log = log

    def __getattr__(self, name):
        async def call(*args):
            self.log.append((name, args))
        return call


class FakeKeyboard:
    def __init__(self):
        self.text = ""
        self.text_focus_state = const.KeyboardFocusState.Focused

    async def text_set(self, t):
        self.text = t

    async def text_append(self, t):
        self.text += t

    async def text_get(self):
        return self.text

    async def text_clear(self):
        self.text = ""


class FakeApps:
    def __init__(self, log):
        self.log = log

    async def app_list(self):
        return [SimpleNamespace(name="YouTube", identifier="com.google.ios.youtube"),
                SimpleNamespace(name="Netflix", identifier="com.netflix.Netflix")]

    async def launch_app(self, x):
        self.log.append(("launch", x))


@pytest.fixture
def fake(monkeypatch):
    log = []
    atv = SimpleNamespace(remote_control=FakeRC(log), keyboard=FakeKeyboard(), apps=FakeApps(log), power=FakeRC(log))

    async def connect(device=None):
        return atv

    monkeypatch.setattr(server.remote, "connect", connect)
    return log, atv


def text_of(result):
    return " ".join(getattr(c, "text", "") for c in result.content)


async def call_error(name, args):
    from mcp.server.mcpserver.exceptions import ToolError

    with pytest.raises(ToolError) as e:
        await server.mcp.call_tool(name, args)
    return str(e.value)


async def test_tool_list_is_complete():
    names = {t.name for t in await server.mcp.list_tools()}
    for expected in ["discover", "pair_start", "pair_finish", "status", "press", "press_sequence", "swipe",
                     "type_text", "read_text", "list_apps", "open_app", "now_playing", "playback", "power",
                     "volume", "screenshot", "watch_screen", "record_screen", "developer_pair_start",
                     "developer_pair_finish", "developer_status", "mount_developer_image"]:
        assert expected in names


async def test_press_maps_buttons_and_actions(fake):
    log, _ = fake
    await server.mcp.call_tool("press", {"button": "back", "action": "hold"})
    await server.mcp.call_tool("press", {"button": "volume_up", "repeat": 2, "delay": 0})
    assert log[0] == ("menu", (const.InputAction.Hold,))
    assert log[1:] == [("volume_up", ()), ("volume_up", ())]


async def test_press_sequence(fake):
    log, _ = fake
    await server.mcp.call_tool("press_sequence", {"buttons": ["down", "right:double", "select"], "delay": 0})
    assert [n for n, _ in log] == ["down", "right", "select"]
    assert log[1][1] == (const.InputAction.DoubleTap,)


async def test_bad_button_is_a_readable_error(fake):
    assert "Unknown button" in await call_error("press", {"button": "jump"})


async def test_type_and_read_text(fake):
    await server.mcp.call_tool("type_text", {"text": "star wars"})
    result = await server.mcp.call_tool("type_text", {"text": " andor", "mode": "append"})
    assert "star wars andor" in text_of(result)


async def test_open_app_by_name(fake):
    log, _ = fake
    result = await server.mcp.call_tool("open_app", {"app": "netflix"})
    assert ("launch", "com.netflix.Netflix") in log
    assert "Netflix" in text_of(result)


async def test_screenshot_scales_and_reports(monkeypatch, tmp_path):
    img = Image.new("RGB", (3840, 2160), (200, 0, 0))
    buf = io.BytesIO()
    img.save(buf, "PNG")

    async def fake_shot():
        return buf.getvalue()

    monkeypatch.setattr(server.devtools, "screenshot", fake_shot)
    out = tmp_path / "full.png"
    result = await server.mcp.call_tool("screenshot", {"save_to": str(out)})
    kinds = [c.type for c in result.content]
    assert "image" in kinds
    assert "3840x2160 via devtools" in text_of(result)
    assert out.read_bytes() == buf.getvalue()


async def test_screenshot_errors_explain_both_routes(monkeypatch):
    from appletv_mcp.devtools import DevToolsError

    async def no_dev():
        raise DevToolsError("no developer pairing")

    monkeypatch.setattr(server.devtools, "screenshot", no_dev)
    monkeypatch.setenv("APPLETV_MCP_CAPTURE_HELPER", "/nonexistent/atv-capture")
    msg = await call_error("screenshot", {})
    assert "devtools: no developer pairing" in msg and "quicktime:" in msg
