"""End-to-end over the real Companion protocol, against pyatv's own fake Apple TV.

pyatv ships its fake device only in its source distribution. CI downloads that and
points PYATV_SOURCE at it; locally:  pip download --no-binary :all: --no-deps pyatv==<ver>
and extract. Skipped when PYATV_SOURCE is not set.
"""

import asyncio
import os
import sys

import pytest

SRC = os.environ.get("PYATV_SOURCE")
pytestmark = pytest.mark.skipif(not SRC, reason="PYATV_SOURCE not set")


@pytest.fixture
async def fake_tv(monkeypatch, tmp_path):
    sys.path.insert(0, SRC)
    for mod in [m for m in sys.modules if m == "tests" or m.startswith("tests.")]:
        del sys.modules[mod]
    from pyatv.auth.server_auth import CLIENT_CREDENTIALS
    from pyatv.conf import AppleTV, ManualService
    from pyatv.const import Protocol
    from tests.fake_device import FakeAppleTV

    from appletv_mcp import server
    from appletv_mcp.remote import RemoteManager

    fake = FakeAppleTV(asyncio.get_running_loop(), test_mode=False)
    _, usecase = fake.add_service(Protocol.Companion)
    await fake.start()
    usecase.set_installed_apps({"com.google.ios.youtube": "YouTube", "com.netflix.Netflix": "Netflix"})
    usecase.set_available_accounts({"AAAA": "Alice", "BBBB": "Bob"})

    conf = AppleTV("127.0.0.1", "Fake TV")
    conf.add_service(ManualService(None, Protocol.Companion, fake.get_port(Protocol.Companion), {},
                                   credentials=CLIENT_CREDENTIALS))
    conf.add_service(ManualService("fakeairplayid", Protocol.AirPlay, 0, {}))

    manager = RemoteManager(storage_path=str(tmp_path / "pyatv.conf"))
    manager._configs[conf.identifier] = conf
    monkeypatch.setattr(server, "remote", manager)
    yield server, fake.get_state(Protocol.Companion)
    await manager.close()
    await fake.stop()
    sys.path.remove(SRC)


def text(result):
    return " ".join(getattr(c, "text", "") for c in result.content)


async def until(pred, timeout=5.0):
    end = asyncio.get_running_loop().time() + timeout
    while not pred():
        assert asyncio.get_running_loop().time() < end, "condition not met in time"
        await asyncio.sleep(0.05)


async def test_buttons_reach_the_tv(fake_tv):
    server, state = fake_tv
    await server.mcp.call_tool("press", {"button": "select"})
    await until(lambda: state.latest_button == "select")
    await server.mcp.call_tool("press_sequence", {"buttons": ["down", "left", "menu"], "delay": 0.05})
    await until(lambda: state.latest_button == "menu")
    await server.mcp.call_tool("press", {"button": "home"})
    await until(lambda: state.latest_button == "home")


async def test_apps_by_name_and_url(fake_tv):
    server, state = fake_tv
    apps = await server.mcp.call_tool("list_apps", {})
    assert "Netflix" in text(apps)
    await server.mcp.call_tool("open_app", {"app": "youtube"})
    await until(lambda: state.active_app == "com.google.ios.youtube")
    await server.mcp.call_tool("open_app", {"app": "com.netflix.Netflix://title/123"})
    await until(lambda: state.open_url == "com.netflix.Netflix://title/123")


async def test_typing(fake_tv):
    server, state = fake_tv
    result = await server.mcp.call_tool("type_text", {"text": "the bear"})
    assert "the bear" in text(result)
    await until(lambda: state.rti_text == "the bear")
    await server.mcp.call_tool("type_text", {"text": " s3", "mode": "append"})
    await until(lambda: state.rti_text == "the bear s3")
    await server.mcp.call_tool("clear_text", {})
    await until(lambda: not state.rti_text)


async def test_accounts_and_power(fake_tv):
    server, state = fake_tv
    assert "Bob" in text(await server.mcp.call_tool("list_accounts", {}))
    await server.mcp.call_tool("switch_account", {"account": "bob"})
    await until(lambda: state.active_account == "BBBB")
    await server.mcp.call_tool("press", {"button": "suspend"})
    await until(lambda: state.powered_on is False)
    await server.mcp.call_tool("press", {"button": "wakeup"})
    await until(lambda: state.powered_on is True)


async def test_status_reports_features(fake_tv):
    server, _ = fake_tv
    result = await server.mcp.call_tool("status", {})
    body = text(result)
    assert "Fake TV" in body
    assert "TextSet" in body
