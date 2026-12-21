import io

import pytest
from PIL import Image

from appletv_mcp import images
from appletv_mcp.remote import RemoteError, match_app, normalize_action, normalize_button

APPS = [("YouTube", "com.google.ios.youtube"), ("Apple TV", "com.apple.TVWatchList"),
        ("Apple Music", "com.apple.TVMusic"), ("Netflix", "com.netflix.Netflix")]


def test_buttons_and_aliases():
    assert normalize_button("Back") == "menu"
    assert normalize_button("play-pause") == "play_pause"
    assert normalize_button("OK") == "select"
    with pytest.raises(RemoteError):
        normalize_button("jump")


def test_actions():
    assert normalize_action("hold").name == "Hold"
    with pytest.raises(RemoteError):
        normalize_action("triple")


def test_match_app_exact_and_loose():
    assert match_app(APPS, "youtube") == APPS[0]
    assert match_app(APPS, "com.netflix.Netflix") == APPS[3]
    assert match_app(APPS, "netf") == APPS[3]
    assert match_app(APPS, "Disney") is None
    with pytest.raises(RemoteError):
        match_app(APPS, "apple")


def test_images_scale_down():
    img = Image.new("RGB", (3840, 2160), (10, 20, 30))
    buf = io.BytesIO()
    img.save(buf, "PNG")
    data, fmt, size = images.prepare(buf.getvalue(), max_width=1280)
    assert size == (3840, 2160)
    assert fmt == "jpeg"
    assert Image.open(io.BytesIO(data)).size == (1280, 720)
    data, fmt, _ = images.prepare(buf.getvalue(), max_width=0, fmt="png")
    assert Image.open(io.BytesIO(data)).size == (3840, 2160)


def test_device_summary_on_a_manual_config():
    from pyatv import conf
    from pyatv.const import Protocol

    from appletv_mcp.remote import device_summary

    c = conf.AppleTV("10.0.0.5", "Living Room", properties={"_companion-link._tcp.local": {"rpmd": "AppleTV14,1"}})
    c.add_service(conf.ManualService("ID1", Protocol.Companion, 49153, {}, credentials="abc"))
    s = device_summary(c)
    assert s["name"] == "Living Room"
    assert s["services"][0]["protocol"] == "companion"
    assert s["services"][0]["has_credentials"] is True
