#!/usr/bin/env python3
"""Stands in for the Swift atv-capture helper in tests: same commands, same JSON lines."""
import json
import struct
import sys
import zlib


def png(w, h, rgb):
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def say(o):
    print(json.dumps(o), flush=True)


cmd = sys.argv[1] if len(sys.argv) > 1 else "list"
if cmd == "list":
    say({"devices": [{"name": "Living Room", "model": "AppleTV14,1", "muxed": True, "video": True}]})
elif cmd == "serve":
    n = 0
    say({"ready": True, "device": "Living Room", "model": "AppleTV14,1", "width": 1920, "height": 1080})
    for line in sys.stdin:
        parts = line.strip().split(" ", 1)
        if parts[0] == "quit":
            break
        if parts[0] == "frame":
            n += 1
            with open(parts[1], "wb") as f:
                f.write(png(1920, 1080, (n * 40 % 256, 0, 0)))
            say({"path": parts[1], "width": 1920, "height": 1080, "age_ms": 16, "running": True})
        else:
            say({"error": "unknown"})
