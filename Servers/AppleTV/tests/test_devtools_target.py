"""The developer tunnel only ever reaches an Apple TV: with an iPhone and an Apple TV both paired
in Xcode, it picks the Apple TV, and it refuses to send anything when what answered isn't one."""

import os
import sys
import types

import pytest

from atv_devtools import core

FAKE_XCRUN = os.path.join(os.path.dirname(__file__), "..", "..", "AppleDevices", "scripts", "fake_xcrun.py")


class FakeRsd:
    def __init__(self, product_type):
        self.product_type = product_type
        self.closed = False

    async def close(self):
        self.closed = True


def install_fake_tunnel(monkeypatch, product_type):
    seen = {}

    async def establish_native_rsd(serial=None):
        seen["serial"] = serial
        seen["rsd"] = FakeRsd(product_type)
        return seen["rsd"]

    mod = types.ModuleType("pymobiledevice3.remote.native_tunnel")
    mod.establish_native_rsd = establish_native_rsd
    monkeypatch.setitem(sys.modules, "pymobiledevice3.remote.native_tunnel", mod)
    return seen


def test_xcode_apple_tvs_lists_only_apple_tvs(monkeypatch, tmp_path):
    monkeypatch.setenv("APPLE_DEVICE_MCP_XCRUN", FAKE_XCRUN)
    monkeypatch.setenv("FAKE_DEVICECTL_LOG", str(tmp_path / "log"))
    tvs = core._xcode_apple_tvs()
    assert tvs == [{"udid": "UDID-TV", "name": "Fake Apple TV"}]


@pytest.mark.parametrize("product,ok", [("AppleTV14,1", True), ("iPhone15,2", False)])
async def test_native_tunnel_targets_the_apple_tv(monkeypatch, tmp_path, product, ok):
    monkeypatch.setenv("APPLE_DEVICE_MCP_XCRUN", FAKE_XCRUN)
    monkeypatch.setenv("FAKE_DEVICECTL_LOG", str(tmp_path / "log"))
    monkeypatch.setenv("APPLETV_MCP_TUNNEL", "native")
    monkeypatch.delenv("APPLETV_MCP_DEV_UDID", raising=False)
    monkeypatch.setattr(core, "IS_DARWIN", True)
    seen = install_fake_tunnel(monkeypatch, product)
    dt = core.DevTools()
    try:
        if ok:
            assert await dt.rsd() is seen["rsd"]
        else:
            with pytest.raises(core.DevToolsError, match="not an Apple TV"):
                await dt.rsd()
            assert seen["rsd"].closed and dt._rsd is None
        assert seen["serial"] == "UDID-TV"
    finally:
        await dt.close()
