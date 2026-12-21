"""Shrink screenshots so they fit comfortably in a model's context."""

from __future__ import annotations

import io
from typing import Tuple


def prepare(png: bytes, max_width: int = 1280, fmt: str = "jpeg", quality: int = 85) -> Tuple[bytes, str, tuple[int, int]]:
    """Return (bytes, format, original_size). max_width <= 0 keeps full size."""
    from PIL import Image

    img = Image.open(io.BytesIO(png))
    size = img.size
    fmt = fmt.lower()
    if fmt == "jpg":
        fmt = "jpeg"
    if max_width and max_width > 0 and img.width > max_width:
        h = round(img.height * max_width / img.width)
        img = img.resize((max_width, h), Image.LANCZOS)
    buf = io.BytesIO()
    if fmt == "jpeg":
        img.convert("RGB").save(buf, "JPEG", quality=quality, optimize=True)
    elif fmt == "png":
        img.save(buf, "PNG", optimize=True)
    else:
        raise ValueError("format must be jpeg or png")
    return buf.getvalue(), fmt, size
