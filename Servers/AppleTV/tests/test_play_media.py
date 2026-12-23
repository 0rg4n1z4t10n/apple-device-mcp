"""play_media needs pyatv's AirPlay remote-control queue (patched in by scripts/patch_pyatv.py)."""

import os

import pytest

from appletv_mcp import server


def test_pyatv_carries_the_play_url_fix():
    if os.environ.get("APPLETV_EXPECT_PATCHED_PYATV") != "1" and not server._pyatv_can_play_url():
        pytest.skip("pyatv here isn't patched (CI patches it)")
    assert server._pyatv_can_play_url()


async def test_play_media_refuses_what_it_cannot_play(tmp_path):
    if not server._pyatv_can_play_url():
        pytest.skip("pyatv here isn't patched")
    fn = getattr(server.play_media, "fn", server.play_media)
    with pytest.raises(Exception, match="neither an http"):
        await fn(str(tmp_path / "missing.mp4"))


async def test_stream_audio_refuses_a_missing_file(tmp_path):
    fn = getattr(server.stream_audio, "fn", server.stream_audio)
    with pytest.raises(Exception, match="neither an http"):
        await fn(str(tmp_path / "missing.m4a"))
