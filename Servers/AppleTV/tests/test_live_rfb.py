"""The helper's RFB reader for Device Hub's live picture, against a tiny RFB server."""

import asyncio
import io
import struct

from PIL import Image

from atv_devtools.live import RfbClient

W, H = 4, 2


async def serve(reader, writer):
    writer.write(b"RFB 003.008\n")
    await reader.readexactly(12)
    writer.write(b"\x01\x02")  # one security type: VNC Auth
    await reader.readexactly(1)
    writer.write(b"\x00" * 16)
    await reader.readexactly(16)
    writer.write(struct.pack(">I", 0))
    await reader.readexactly(1)  # ClientInit
    pf = struct.pack(">BBBBHHHBBB3x", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
    name = b"Apple TV"
    writer.write(struct.pack(">HH", W, H) + pf + struct.pack(">I", len(name)) + name)
    await writer.drain()
    await reader.readexactly(4 + 8)  # SetEncodings with two encodings
    while True:
        try:
            req = await reader.readexactly(10)
        except asyncio.IncompleteReadError:
            return
        assert req[0] == 3
        writer.write(b"\x02")  # a Bell first, which the client must skip
        # BGRX little-endian: red pixel = 00 00 FF 00, green = 00 FF 00 00
        top = b"\x00\x00\xff\x00" * W
        bottom = b"\x00\xff\x00\x00" * W
        writer.write(struct.pack(">BxH", 0, 1) + struct.pack(">HHHHi", 0, 0, W, H, 0) + top + bottom)
        await writer.drain()


async def test_reads_a_frame_as_png():
    server = await asyncio.start_server(serve, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    try:
        client = await RfbClient.connect("127.0.0.1", port, "pw")
        assert (client.width, client.height, client.name) == (W, H, "Apple TV")
        raw, w, h = await client.frame()
        img = Image.open(io.BytesIO(client.to_png(raw, w, h))).convert("RGB")
        assert img.size == (W, H)
        assert img.getpixel((0, 0)) == (255, 0, 0)
        assert img.getpixel((3, 1)) == (0, 255, 0)
        raw2, _, _ = await client.frame()
        assert raw2 == raw
        await client.close()
    finally:
        server.close()
        await server.wait_closed()
