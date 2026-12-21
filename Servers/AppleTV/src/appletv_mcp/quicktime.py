"""QuickTime route: the bundled `atv-capture` helper grabs a frame the way QuickTime does.

QuickTime lists an Apple TV as a camera once the Apple TV is paired with the Mac
(Xcode's Devices window). The helper opts into CoreMediaIO screen-capture devices
and reads one frame through AVFoundation. macOS asks for Camera permission for the
app that runs the server the first time.
"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path
from typing import Any, Optional


class QuickTimeError(Exception):
    pass


def helper_path() -> Optional[str]:
    env = os.environ.get("APPLETV_MCP_CAPTURE_HELPER")
    if env:
        return env
    here = Path(sys.executable).resolve().parent
    for cand in (here / "atv-capture", here.parent / "bin" / "atv-capture", Path("/usr/local/lib/appletv-mcp/atv-capture")):
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return shutil.which("atv-capture")


async def _run(args: list[str], timeout: float) -> dict[str, Any]:
    exe = helper_path()
    if exe is None:
        raise QuickTimeError("The atv-capture helper is not installed (it ships in the macOS package).")
    try:
        proc = await asyncio.create_subprocess_exec(exe, *args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    except OSError as e:
        raise QuickTimeError(f"Could not run atv-capture: {e}") from e
    try:
        out, err = await asyncio.wait_for(proc.communicate(), timeout)
    except asyncio.TimeoutError:
        proc.kill()
        raise QuickTimeError("atv-capture timed out.") from None
    try:
        data = json.loads(out.decode() or "{}")
    except json.JSONDecodeError:
        raise QuickTimeError(f"atv-capture failed: {err.decode().strip() or out.decode().strip()}") from None
    if proc.returncode != 0 or "error" in data:
        raise QuickTimeError(data.get("error") or err.decode().strip() or "atv-capture failed")
    return data


async def list_devices(wait: float = 4.0) -> list[dict[str, Any]]:
    data = await _run(["list", "--wait", str(wait)], timeout=wait + 15)
    return data.get("devices", [])


async def snapshot(name: Optional[str] = None, wait: float = 6.0) -> bytes:
    with tempfile.TemporaryDirectory() as d:
        out = Path(d) / "frame.png"
        args = ["snapshot", "--out", str(out), "--wait", str(wait)]
        if name:
            args += ["--name", name]
        await _run(args, timeout=wait + 30)
        return out.read_bytes()
