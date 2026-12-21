"""QuickTime route: see the Apple TV the way QuickTime Player's New Movie Recording does.

macOS can receive an Apple TV on the same network as a video device. It comes from
CoreMediaIO "screen capture devices", which AVFoundation hides until a process opts
in. The bundled `atv-capture` helper opts in, opens the Apple TV like a camera and
keeps the capture running, so each new frame is ready in a fraction of a second.

Nothing is installed on the Apple TV and Xcode is not needed. macOS asks once for
Camera access for the app that runs the server, and the TV may ask once to allow
this Mac.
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
    for cand in (here / "atv-capture", Path("/usr/local/lib/appletv-mcp/atv-capture")):
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return shutil.which("atv-capture")


def _exe() -> str:
    exe = helper_path()
    if exe is None:
        raise QuickTimeError("The atv-capture helper is not installed (it ships in the macOS package).")
    return exe


def _parse(line: bytes, err: bytes = b"") -> dict[str, Any]:
    try:
        data = json.loads(line.decode() or "{}")
    except json.JSONDecodeError:
        raise QuickTimeError(f"atv-capture failed: {err.decode().strip() or line.decode().strip()}") from None
    if "error" in data:
        raise QuickTimeError(data["error"])
    return data


async def list_devices(wait: float = 4.0) -> list[dict[str, Any]]:
    try:
        proc = await asyncio.create_subprocess_exec(
            _exe(), "list", "--wait", str(wait), stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE
        )
    except OSError as e:
        raise QuickTimeError(f"Could not run atv-capture: {e}") from e
    try:
        out, err = await asyncio.wait_for(proc.communicate(), wait + 15)
    except asyncio.TimeoutError:
        proc.kill()
        raise QuickTimeError("atv-capture timed out.") from None
    return _parse(out, err).get("devices", [])


class LiveCapture:
    """One long-running `atv-capture serve` process; frames on demand."""

    def __init__(self) -> None:
        self.name = os.environ.get("APPLETV_MCP_CAPTURE_NAME") or None
        self.discovery_wait = float(os.environ.get("APPLETV_MCP_CAPTURE_WAIT", "8"))
        self.first_frame_timeout = float(os.environ.get("APPLETV_MCP_FIRST_FRAME_TIMEOUT", "45"))
        self._proc: Optional[asyncio.subprocess.Process] = None
        self._info: dict[str, Any] = {}
        self._lock = asyncio.Lock()
        self._dir = tempfile.mkdtemp(prefix="appletv-mcp-")
        self._n = 0
        # Stop capturing after this long without a request, so the Mac isn't receiving video for nothing.
        self.idle_stop = float(os.environ.get("APPLETV_MCP_CAPTURE_IDLE", "120"))
        self._idle_task: Optional[asyncio.Task] = None

    @property
    def running(self) -> bool:
        return self._proc is not None and self._proc.returncode is None

    @property
    def info(self) -> dict[str, Any]:
        return dict(self._info)

    async def _start(self, name: Optional[str]) -> None:
        args = ["serve", "--wait", str(self.discovery_wait), "--first-frame-timeout", str(self.first_frame_timeout)]
        name = name or self.name
        if name:
            args += ["--name", name]
        try:
            proc = await asyncio.create_subprocess_exec(
                _exe(), *args, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
        except OSError as e:
            raise QuickTimeError(f"Could not run atv-capture: {e}") from e
        assert proc.stdout is not None
        try:
            line = await asyncio.wait_for(proc.stdout.readline(), self.discovery_wait + self.first_frame_timeout + 30)
        except asyncio.TimeoutError:
            proc.kill()
            raise QuickTimeError("The Apple TV picture did not start in time.") from None
        if not line:
            err = b""
            if proc.stderr is not None:
                try:
                    err = await asyncio.wait_for(proc.stderr.read(), 2)
                except asyncio.TimeoutError:
                    pass
            raise QuickTimeError(f"atv-capture stopped: {err.decode().strip() or 'no output'}")
        data = _parse(line)
        if not data.get("ready"):
            proc.kill()
            raise QuickTimeError(f"atv-capture did not start: {data}")
        self._proc = proc
        self._info = data

    async def _request(self, cmd: str) -> dict[str, Any]:
        proc = self._proc
        assert proc is not None and proc.stdin is not None and proc.stdout is not None
        proc.stdin.write((cmd + "\n").encode())
        await proc.stdin.drain()
        line = await asyncio.wait_for(proc.stdout.readline(), 30)
        if not line:
            raise ConnectionError("atv-capture stopped")
        return _parse(line)

    async def frame(self, name: Optional[str] = None) -> tuple[bytes, dict[str, Any]]:
        """PNG bytes of the newest frame, plus details (size, age_ms)."""
        async with self._lock:
            for attempt in range(2):
                if not self.running:
                    await self._start(name)
                self._n += 1
                path = os.path.join(self._dir, f"frame-{self._n % 4}.png")
                try:
                    data = await self._request(f"frame {path}")
                except (ConnectionError, BrokenPipeError, asyncio.TimeoutError):
                    await self.close()
                    if attempt == 0:
                        continue
                    raise QuickTimeError("The Apple TV picture stopped. Check that the TV is awake.") from None
                self._arm_idle()
                return Path(path).read_bytes(), {**self._info, **data}
        raise QuickTimeError("No frame.")  # pragma: no cover

    def _arm_idle(self) -> None:
        if self._idle_task is not None:
            self._idle_task.cancel()
        if self.idle_stop > 0:
            self._idle_task = asyncio.create_task(self._stop_when_idle())

    async def _stop_when_idle(self) -> None:
        try:
            await asyncio.sleep(self.idle_stop)
        except asyncio.CancelledError:
            return
        async with self._lock:
            await self.close()

    async def close(self) -> None:
        proc = self._proc
        self._proc = None
        if proc is None or proc.returncode is not None:
            return
        try:
            if proc.stdin:
                proc.stdin.write(b"quit\n")
                await proc.stdin.drain()
            await asyncio.wait_for(proc.wait(), 5)
        except (asyncio.TimeoutError, BrokenPipeError, ConnectionResetError):
            proc.kill()
