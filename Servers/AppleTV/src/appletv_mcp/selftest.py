"""Import every module the server loads lazily, so a frozen build proves it bundled them."""

from __future__ import annotations

import importlib
import json

MODULES = [
    "appletv_mcp.server",
    "pyatv",
    "pyatv.protocols.companion",
    "pyatv.protocols.airplay",
    "pyatv.protocols.mrp",
    "pyatv.protocols.raop",
    "pyatv.protocols.dmap",
    "pyatv.storage.file_storage",
    "PIL.Image",
]


def run() -> int:
    failures = {}
    for m in MODULES:
        try:
            importlib.import_module(m)
        except Exception as e:  # noqa: BLE001
            failures[m] = f"{type(e).__name__}: {e}"
    from PIL import Image
    import io

    buf = io.BytesIO()
    Image.new("RGB", (4, 4)).save(buf, "JPEG")
    print(json.dumps({"ok": not failures, "failures": failures, "modules": len(MODULES)}, indent=2))
    return 1 if failures else 0
