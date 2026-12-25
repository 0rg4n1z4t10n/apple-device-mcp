# SPDX-License-Identifier: Apache-2.0
"""JSON-lines RPC over stdin/stdout.

Request:  {"id": 1, "method": "screenshot", "params": {}}
Response: {"id": 1, "result": ...} or {"id": 1, "error": "message"}
Bytes travel as {"__b64__": "..."}.
"""

from __future__ import annotations

import asyncio
import base64
import importlib
import json
import logging
import sys
from pathlib import Path
from typing import Any

from .core import DevTools, DevToolsError

SELFTEST_MODULES = [
    "pymobiledevice3.bonjour",
    "pymobiledevice3.pair_records",
    "pymobiledevice3.remote.tunnel_service",
    "pymobiledevice3.remote.userspace_tunnel",
    "pymobiledevice3.remote.native_tunnel",
    "pymobiledevice3.remote.core_device.screen_capture_service",
    "pymobiledevice3.services.dvt.instruments.dvt_provider",
    "pymobiledevice3.services.dvt.instruments.screenshot",
    "pymobiledevice3.services.mobile_image_mounter",
    "pymobiledevice3.remote.core_device.hid_service",
    "pymobiledevice3.remote.core_device.display_service",
    "pymobiledevice3.remote.core_device.device_info",
    "pymobiledevice3.remote.core_device.vnc_server",
    "pymobiledevice3.remote.core_device.vt_jpeg",
    "pymobiledevice3.services.amfi",
    "pymobiledevice3.dtx_service_provider",
    "atv_devtools.live",
]


def encode(obj: Any) -> Any:
    if isinstance(obj, (bytes, bytearray)):
        return {"__b64__": base64.b64encode(bytes(obj)).decode()}
    if isinstance(obj, dict):
        return {k: encode(v) for k, v in obj.items()}
    if isinstance(obj, (list, tuple)):
        return [encode(v) for v in obj]
    return obj


async def serve() -> None:
    dt = DevTools()
    loop = asyncio.get_running_loop()
    write_lock = asyncio.Lock()

    async def handle(req: dict[str, Any]) -> None:
        rid = req.get("id")
        method = req.get("method")
        params = req.get("params") or {}
        try:
            if method == "status":
                result: Any = await dt.status()
            elif method == "browse":
                result = await dt.browse(**params)
            elif method == "pair_start":
                result = await dt.pair_start(**params)
            elif method == "pair_finish":
                result = await dt.pair_finish(**params)
            elif method == "screenshot":
                result = await dt.screenshot()
            elif method == "record":
                result = await dt.record(float(params["seconds"]), Path(params["path"]), params.get("codec", "hevc"))
            elif method == "button":
                result = await dt.button(int(params["usage_page"]), int(params["usage_code"]), float(params.get("hold", 0.05)))
            elif method == "live_frame":
                result = await dt.live_frame()
            elif method == "live_stop":
                result = await dt.live_stop()
            elif method == "os_version":
                result = await dt.os_version()
            elif method == "developer_mode":
                result = await dt.developer_mode(**params)
            elif method == "remote_automation_probe":
                result = await dt.remote_automation_probe()
            elif method == "probe":
                result = await dt.probe(**params)
            elif method == "foreground":
                result = await dt.foreground()
            elif method == "ui_elements":
                result = await dt.ui_elements(**params)
            elif method == "press_element":
                result = await dt.press_element(**params)
            elif method == "has_setup":
                result = dt.has_setup()
            elif method == "mount":
                result = await dt.mount_developer_image()
            elif method == "close":
                await dt.close()
                result = "closed"
            elif method == "ping":
                result = "pong"
            else:
                raise DevToolsError(f"unknown method {method}")
            msg = {"id": rid, "result": encode(result)}
        except DevToolsError as e:
            msg = {"id": rid, "error": str(e)}
        except Exception as e:  # noqa: BLE001
            logging.getLogger(__name__).exception("%s failed", method)
            msg = {"id": rid, "error": f"{type(e).__name__}: {e}"}
        async with write_lock:
            sys.stdout.write(json.dumps(msg) + "\n")
            sys.stdout.flush()

    tasks: set[asyncio.Task] = set()
    while True:
        line = await loop.run_in_executor(None, sys.stdin.readline)
        if not line:
            break
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            continue
        t = asyncio.create_task(handle(req))
        tasks.add(t)
        t.add_done_callback(tasks.discard)
    await dt.close()


def selftest() -> int:
    failures = {}
    for m in SELFTEST_MODULES:
        try:
            importlib.import_module(m)
        except Exception as e:  # noqa: BLE001
            failures[m] = f"{type(e).__name__}: {e}"
    print(json.dumps({"ok": not failures, "failures": failures, "modules": len(SELFTEST_MODULES)}, indent=2))
    return 1 if failures else 0


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    logging.basicConfig(level=logging.DEBUG if "-v" in argv else logging.WARNING, stream=sys.stderr)
    if "--selftest" in argv:
        return selftest()
    if "--version" in argv:
        print("atv-devtools (GPL-3.0-or-later as built, since it includes pymobiledevice3; its own source is Apache-2.0)")
        return 0
    asyncio.run(serve())
    return 0


if __name__ == "__main__":
    sys.exit(main())
