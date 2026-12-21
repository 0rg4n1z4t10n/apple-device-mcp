# SPDX-License-Identifier: GPL-3.0-or-later
"""Live picture through Device Hub's display service (tvOS/iOS 27+).

pymobiledevice3's VncStreamServer already starts the device's RTP/HEVC screen stream
(com.apple.coredevice.displayservice, the same stream Xcode's Device Hub shows) and decodes
it with VideoToolbox. We run it on a loopback port with a random password and read frames
from it with a minimal RFB client, so each frame request costs one framebuffer update.
"""

from __future__ import annotations

import asyncio
import io
import logging
import secrets
import socket
import struct
from typing import Any, Optional

log = logging.getLogger(__name__)


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class RfbClient:
    """Just enough RFB 3.8 to fetch full frames as Raw rectangles."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self.r = reader
        self.w = writer
        self.width = 0
        self.height = 0
        self.bpp = 32
        self.big_endian = False
        self.shifts = (16, 8, 0)
        self.name = ""

    @classmethod
    async def connect(cls, host: str, port: int, password: str, timeout: float = 20.0) -> "RfbClient":
        reader, writer = await asyncio.wait_for(asyncio.open_connection(host, port), timeout)
        c = cls(reader, writer)
        await asyncio.wait_for(c._handshake(password), timeout)
        return c

    async def _handshake(self, password: str) -> None:
        version = await self.r.readexactly(12)
        if not version.startswith(b"RFB "):
            raise ConnectionError(f"not an RFB server: {version!r}")
        self.w.write(b"RFB 003.008\n")
        await self.w.drain()
        n = (await self.r.readexactly(1))[0]
        if n == 0:
            raise ConnectionError("server refused the connection")
        types = await self.r.readexactly(n)
        if 2 in types:
            self.w.write(b"\x02")
            await self.w.drain()
            challenge = await self.r.readexactly(16)
            from pymobiledevice3.remote.core_device.vnc_server import vnc_auth_response

            self.w.write(vnc_auth_response(password, challenge))
        elif 1 in types:
            self.w.write(b"\x01")
        else:
            raise ConnectionError(f"no supported security type in {list(types)}")
        await self.w.drain()
        (result,) = struct.unpack(">I", await self.r.readexactly(4))
        if result != 0:
            raise ConnectionError("RFB authentication failed")
        self.w.write(b"\x01")  # ClientInit: shared
        await self.w.drain()
        hdr = await self.r.readexactly(24)
        self.width, self.height = struct.unpack(">HH", hdr[:4])
        bpp, _depth, big, _true, _rmax, _gmax, _bmax, rs, gs, bs = struct.unpack(">BBBBHHHBBB", hdr[4:17])
        self.bpp, self.big_endian, self.shifts = bpp, bool(big), (rs, gs, bs)
        (name_len,) = struct.unpack(">I", hdr[20:24])
        self.name = (await self.r.readexactly(name_len)).decode("utf-8", "replace")
        # Ask for Raw plus DesktopSize so a resolution change is announced rather than breaking us.
        self.w.write(struct.pack(">BxH", 2, 2) + struct.pack(">ii", 0, -223))
        await self.w.drain()

    async def frame(self, timeout: float = 20.0) -> tuple[bytes, int, int]:
        """Request a full update; return (raw pixels, width, height) in the server's pixel format."""
        self.w.write(struct.pack(">BBHHHH", 3, 0, 0, 0, self.width, self.height))
        await self.w.drain()
        return await asyncio.wait_for(self._read_update(), timeout)

    async def _read_update(self) -> tuple[bytes, int, int]:
        while True:
            mtype = (await self.r.readexactly(1))[0]
            if mtype == 0:
                await self.r.readexactly(1)
                (nrects,) = struct.unpack(">H", await self.r.readexactly(2))
                fb = bytearray(self.width * self.height * (self.bpp // 8))
                for _ in range(nrects):
                    x, y, w, h, enc = struct.unpack(">HHHHi", await self.r.readexactly(12))
                    if enc == -223:  # DesktopSize
                        self.width, self.height = w, h
                        fb = bytearray(w * h * (self.bpp // 8))
                        continue
                    if enc != 0:
                        raise ConnectionError(f"unexpected encoding {enc}")
                    bpp = self.bpp // 8
                    data = await self.r.readexactly(w * h * bpp)
                    for row in range(h):
                        dst = ((y + row) * self.width + x) * bpp
                        fb[dst:dst + w * bpp] = data[row * w * bpp:(row + 1) * w * bpp]
                return bytes(fb), self.width, self.height
            if mtype == 1:  # SetColourMapEntries
                await self.r.readexactly(1)
                _first, count = struct.unpack(">HH", await self.r.readexactly(4))
                await self.r.readexactly(count * 6)
            elif mtype == 2:  # Bell
                continue
            elif mtype == 3:  # ServerCutText
                await self.r.readexactly(3)
                (length,) = struct.unpack(">I", await self.r.readexactly(4))
                await self.r.readexactly(length)
            else:
                raise ConnectionError(f"unexpected RFB message {mtype}")

    def to_png(self, raw: bytes, width: int, height: int) -> bytes:
        from PIL import Image

        if self.bpp != 32:
            raise ValueError(f"unsupported pixel size {self.bpp}")
        # Byte index of each channel in a little-endian 32-bit pixel.
        rs, gs, bs = self.shifts
        idx = {c: (s // 8 if not self.big_endian else 3 - s // 8) for c, s in zip("RGB", (rs, gs, bs))}
        layout = [""] * 4
        for c, i in idx.items():
            layout[i] = c
        mode = "".join(ch or "X" for ch in layout)
        img = Image.frombuffer("RGB", (width, height), raw, "raw", mode, 0, 1)
        buf = io.BytesIO()
        img.save(buf, "PNG")
        return buf.getvalue()

    async def close(self) -> None:
        try:
            self.w.close()
            await self.w.wait_closed()
        except Exception:  # noqa: BLE001
            pass


class LiveStream:
    def __init__(self) -> None:
        self._server_task: Optional[asyncio.Task] = None
        self._client: Optional[RfbClient] = None
        self._lock = asyncio.Lock()

    @property
    def running(self) -> bool:
        return self._client is not None and self._server_task is not None and not self._server_task.done()

    async def start(self, rsd: Any) -> dict[str, Any]:
        from pymobiledevice3.remote.core_device.vnc_server import VncStreamServer

        port = _free_port()
        password = secrets.token_hex(4)
        server = VncStreamServer(rsd, bind="127.0.0.1", port=port, password=password)
        self._server_task = asyncio.create_task(server.serve())
        last: Optional[BaseException] = None
        for _ in range(60):
            if self._server_task.done():
                exc = self._server_task.exception()
                raise RuntimeError(f"live stream stopped: {type(exc).__name__}: {exc}") from exc
            try:
                self._client = await RfbClient.connect("127.0.0.1", port, password)
                return {"width": self._client.width, "height": self._client.height, "name": self._client.name}
            except (OSError, ConnectionError, asyncio.TimeoutError) as e:
                last = e
                await asyncio.sleep(0.5)
        await self.stop()
        raise RuntimeError(f"live stream did not come up: {last}")

    async def frame(self, rsd: Any) -> bytes:
        async with self._lock:
            if not self.running:
                await self.stop()
                await self.start(rsd)
            assert self._client is not None
            raw, w, h = await self._client.frame()
            return self._client.to_png(raw, w, h)

    async def stop(self) -> None:
        if self._client is not None:
            await self._client.close()
            self._client = None
        if self._server_task is not None:
            self._server_task.cancel()
            try:
                await self._server_task
            except BaseException:  # noqa: BLE001
                pass
            self._server_task = None
