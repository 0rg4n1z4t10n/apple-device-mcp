"""Client for the atv-devtools helper process (Xcode route: screenshots and recording).

The helper is a separate program because it uses pymobiledevice3, which is
distributed under GPL-3.0-or-later; this server talks to it only over stdin/stdout JSON lines.
"""

from __future__ import annotations

import asyncio
import base64
import itertools
import json
import logging
import os
import shutil
import sys
from pathlib import Path
from typing import Any, Optional

log = logging.getLogger(__name__)


class DevToolsError(Exception):
    """A failure with a message meant for the agent."""


def helper_command() -> list[str]:
    env = os.environ.get("APPLETV_MCP_DEVTOOLS_HELPER")
    if env:
        return [env]
    if getattr(sys, "frozen", False):
        here = Path(sys.executable).resolve().parent
        cand = here / "atv-devtools"
        if cand.exists():
            return [str(cand)]
    found = shutil.which("atv-devtools")
    if found:
        return [found]
    return [sys.executable, "-m", "atv_devtools"]


def _decode(obj: Any) -> Any:
    if isinstance(obj, dict):
        if set(obj) == {"__b64__"}:
            return base64.b64decode(obj["__b64__"])
        return {k: _decode(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_decode(v) for v in obj]
    return obj


class DevTools:
    def __init__(self) -> None:
        self._proc: Optional[asyncio.subprocess.Process] = None
        self._reader: Optional[asyncio.Task] = None
        self._pending: dict[int, asyncio.Future] = {}
        self._ids = itertools.count(1)
        self._start_lock = asyncio.Lock()
        self._os_major: Optional[int] = None
        self._loop: Optional[asyncio.AbstractEventLoop] = None

    async def _ensure(self) -> asyncio.subprocess.Process:
        loop = asyncio.get_running_loop()
        if self._loop is not loop:
            # Started under another event loop (tests, or a restarted server): start afresh.
            if self._proc is not None and self._proc.returncode is None:
                self._proc.kill()
            self._proc = None
            self._pending.clear()
            self._start_lock = asyncio.Lock()
            self._loop = loop
        async with self._start_lock:
            if self._proc is not None and self._proc.returncode is None:
                return self._proc
            cmd = helper_command()
            try:
                self._proc = await asyncio.create_subprocess_exec(
                    *cmd, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=None,
                    limit=64 * 1024 * 1024,
                )
            except OSError as e:
                raise DevToolsError(f"Could not start the atv-devtools helper ({e}).") from e
            self._reader = asyncio.create_task(self._read_loop(self._proc))
            return self._proc

    async def _read_loop(self, proc: asyncio.subprocess.Process) -> None:
        assert proc.stdout is not None
        while True:
            line = await proc.stdout.readline()
            if not line:
                break
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            fut = self._pending.pop(msg.get("id"), None)
            if fut is not None and not fut.done():
                fut.set_result(msg)
        for fut in self._pending.values():
            if not fut.done():
                fut.set_exception(DevToolsError("The atv-devtools helper stopped."))
        self._pending.clear()

    async def call(self, method: str, timeout: float = 90.0, **params: Any) -> Any:
        proc = await self._ensure()
        rid = next(self._ids)
        fut: asyncio.Future = asyncio.get_running_loop().create_future()
        self._pending[rid] = fut
        assert proc.stdin is not None
        proc.stdin.write((json.dumps({"id": rid, "method": method, "params": params}) + "\n").encode())
        await proc.stdin.drain()
        try:
            msg = await asyncio.wait_for(fut, timeout)
        except asyncio.TimeoutError:
            self._pending.pop(rid, None)
            raise DevToolsError(f"The Apple TV did not answer '{method}' within {timeout:.0f}s.") from None
        if "error" in msg:
            raise DevToolsError(msg["error"])
        return _decode(msg.get("result"))

    async def status(self) -> dict[str, Any]:
        return await self.call("status", timeout=20)

    async def browse(self, timeout: float = 4.0) -> list[dict[str, Any]]:
        return await self.call("browse", timeout=timeout + 10)

    async def pair_start(self, name: Optional[str] = None) -> dict[str, Any]:
        return await self.call("pair_start", timeout=45, name=name)

    async def pair_finish(self, pin: str) -> dict[str, Any]:
        return await self.call("pair_finish", timeout=75, pin=pin)

    async def screenshot(self) -> bytes:
        data = await self.call("screenshot", timeout=180)
        if not isinstance(data, (bytes, bytearray)):
            raise DevToolsError("The helper returned no image.")
        return bytes(data)

    async def record(self, seconds: float, path: Path, codec: str = "hevc") -> dict[str, Any]:
        return await self.call("record", timeout=seconds + 120, seconds=seconds, path=str(path), codec=codec)

    async def button(self, usage_page: int, usage_code: int, hold: float = 0.05) -> str:
        return await self.call("button", timeout=60, usage_page=usage_page, usage_code=usage_code, hold=hold)

    async def probe(self, try_screenshot: bool = True, try_button: bool = False) -> dict[str, Any]:
        return await self.call("probe", timeout=900, try_screenshot=try_screenshot, try_button=try_button)

    async def live_frame(self) -> bytes:
        data = await self.call("live_frame", timeout=120)
        if not isinstance(data, (bytes, bytearray)):
            raise DevToolsError("The helper returned no image.")
        return bytes(data)

    async def live_stop(self) -> None:
        if self._proc is not None and self._proc.returncode is None:
            try:
                await self.call("live_stop", timeout=15)
            except DevToolsError:
                pass

    async def os_major(self) -> Optional[int]:
        """Major OS version of the developer-paired device, or None if it can't be reached."""
        if self._os_major is None:
            try:
                v = await self.call("os_version", timeout=60)
                self._os_major = int(str(v).split(".")[0]) if v else None
            except (DevToolsError, ValueError):
                return None
        return self._os_major

    async def developer_mode(self, action: str = "status") -> dict[str, Any]:
        return await self.call("developer_mode", timeout=120, action=action)

    async def remote_automation_probe(self) -> dict[str, Any]:
        return await self.call("remote_automation_probe", timeout=180)

    async def has_setup(self) -> bool:
        try:
            return bool(await self.call("has_setup", timeout=20))
        except DevToolsError:
            return False

    async def mount_developer_image(self) -> str:
        return await self.call("mount", timeout=600)

    async def close(self) -> None:
        proc = self._proc
        if proc is None or proc.returncode is not None:
            return
        try:
            await self.call("close", timeout=10)
        except DevToolsError:
            pass
        if proc.stdin:
            proc.stdin.close()
        try:
            await asyncio.wait_for(proc.wait(), 5)
        except asyncio.TimeoutError:
            proc.kill()
        self._proc = None
