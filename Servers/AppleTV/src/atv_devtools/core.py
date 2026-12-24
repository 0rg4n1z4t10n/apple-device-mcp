# SPDX-License-Identifier: GPL-3.0-or-later
# atv-devtools is a separate program from appletv-mcp. It links pymobiledevice3
# (GPL-3.0-or-later) and is therefore licensed GPL-3.0-or-later. appletv-mcp talks
# to it only over stdin/stdout, as a separate process.
"""Developer-tools layer: what Xcode's Device Hub does with a paired Apple TV.

Built on pymobiledevice3 (https://github.com/doronz88/pymobiledevice3). It reaches
the Apple TV's RemoteXPC developer services (CoreDevice screen capture, DVT
instruments) over a tunnel, without root:

* "userspace": pymobiledevice3's own pairing with the Apple TV (made with
  developer_pair_start / developer_pair_finish, stored in apple-device-mcp's own folder,
  ~/Library/Application Support/apple-device-mcp/appletv/pymobiledevice3, not ~/.pymobiledevice3)
  plus an in-process TCP/IP stack. Needs no Xcode.
* "native": rides the tunnel macOS already keeps for a device paired in Xcode,
  via remotepairingd. Needs the Apple TV paired in Xcode, no root.

Screenshots also need the Developer Disk Image mounted on the Apple TV, which
Xcode does on first use; mount_developer_image does the same.
"""

from __future__ import annotations

import asyncio
import logging
import os
import platform
import queue
import threading
from dataclasses import dataclass
from pathlib import Path


def use_app_home_folder() -> Path:
    """Keeps pymobiledevice3's pairing records and caches in this server's own folder
    (APPLE_DEVICE_MCP_DATA, default ~/Library/Application Support/apple-device-mcp) instead of
    ~/.pymobiledevice3 or ~/.local/share/pymobiledevice3."""
    base = os.environ.get("APPLE_DEVICE_MCP_DATA") or os.path.join(
        os.path.expanduser("~"), "Library", "Application Support", "apple-device-mcp")
    home = Path(base) / "appletv" / "pymobiledevice3"
    home.mkdir(parents=True, exist_ok=True)
    try:
        import pymobiledevice3.common as common

        common._HOMEFOLDER = home  # read by get_home_folder() on every call
    except Exception:  # pragma: no cover - pymobiledevice3 missing is reported elsewhere
        pass
    return home


use_app_home_folder()
from typing import Any, Optional

log = logging.getLogger(__name__)

IS_DARWIN = platform.system() == "Darwin"


class DevToolsError(Exception):
    """A failure with a message meant for the agent."""


SETUP_HINT = (
    "To set up screenshots, either (a) pair this Mac with the Apple TV for developer use with "
    "developer_pair_start / developer_pair_finish (on the Apple TV open Settings > Remotes and Devices > "
    "Remote App and Devices first), or (b) pair the Apple TV in Xcode (Window > Devices and Simulators) "
    "and set APPLETV_MCP_TUNNEL=native."
)


def _instance_label(inst: Any) -> str:
    props = getattr(inst, "properties", {}) or {}
    raw = getattr(inst, "instance", None) or props.get("name") or props.get("identifier") or "Apple TV"
    return str(raw).split("._", 1)[0]


def _xcode_apple_tvs() -> list[dict[str, Any]]:
    """Apple TVs that Xcode (CoreDevice) is paired with: udid and name, from devicectl."""
    import json
    import subprocess
    import tempfile

    xcrun = os.environ.get("APPLE_DEVICE_MCP_XCRUN") or "/usr/bin/xcrun"
    with tempfile.TemporaryDirectory() as d:
        out = os.path.join(d, "devices.json")
        try:
            subprocess.run([xcrun, "devicectl", "list", "devices", "--json-output", out],
                           capture_output=True, timeout=60, check=False)
            with open(out) as f:
                devices = json.load(f).get("result", {}).get("devices", [])
        except Exception:  # noqa: BLE001
            return []
    tvs = []
    for dev in devices:
        hw = dev.get("hardwareProperties", {})
        if (hw.get("platform") or "").lower() == "tvos" or (hw.get("deviceType") or "").lower() == "appletv":
            tvs.append({"udid": hw.get("udid"), "name": dev.get("deviceProperties", {}).get("name")})
    return [t for t in tvs if t["udid"]]


def _is_apple_tv(rsd: Any) -> bool:
    return str(getattr(rsd, "product_type", "") or "").startswith("AppleTV")


def _remote_pairings() -> list[dict[str, Any]]:
    from pymobiledevice3.pair_records import iter_remote_pair_records

    out = []
    for path in iter_remote_pair_records():
        ident = path.name.split("remote_", 1)[1].split(".", 1)[0]
        out.append({"identifier": ident, "record": str(path)})
    return out


@dataclass
class _PairThread:
    thread: threading.Thread
    pin_q: "queue.Queue[str]"
    status_q: "queue.Queue[tuple[str, Any]]"


class DevTools:
    """Owns one developer tunnel to one Apple TV, opened lazily."""

    def __init__(self) -> None:
        self.mode = os.environ.get("APPLETV_MCP_TUNNEL", "auto").strip().lower()
        self.udid = os.environ.get("APPLETV_MCP_DEV_UDID") or None
        self.any_device = bool(self.udid) and os.environ.get("APPLE_DEVICE_MCP_DEVTOOLS_ANY_DEVICE") == "1"
        self.auto_mount = os.environ.get("APPLETV_MCP_AUTO_MOUNT", "1") not in ("0", "false", "no")
        self._tunnel: Any = None
        self._rsd: Any = None
        self._mode_used: Optional[str] = None
        self._lock = asyncio.Lock()
        self._pair: Optional[_PairThread] = None
        self._mounted_checked = False
        from .live import LiveStream

        self._live = LiveStream()

    # -- status --------------------------------------------------------------
    async def status(self) -> dict[str, Any]:
        out: dict[str, Any] = {
            "tunnel_mode_setting": self.mode,
            "connected": self._rsd is not None,
            "mode_in_use": self._mode_used,
            "pymobiledevice3_pairings": [],
        }
        try:
            out["pymobiledevice3_pairings"] = _remote_pairings()
        except Exception as e:  # noqa: BLE001
            out["pairings_error"] = str(e)
        if self._rsd is not None:
            props = (self._rsd.peer_info or {}).get("Properties", {})
            out["device"] = {
                "udid": self._rsd.udid,
                "product_type": self._rsd.product_type,
                "os_version": props.get("OSVersion"),
                "build": props.get("BuildVersion"),
                "name": props.get("DeviceName") or props.get("Name"),
            }
        if not out["pymobiledevice3_pairings"] and self.mode != "native" and self._mode_used is None:
            out["hint"] = SETUP_HINT
        return out

    async def browse(self, timeout: float = 4.0) -> list[dict[str, Any]]:
        """Apple TVs currently offering developer pairing (Remote App and Devices screen open)."""
        from pymobiledevice3.bonjour import browse_remotepairing_manual_pairing

        found = []
        for inst in await browse_remotepairing_manual_pairing(timeout=timeout):
            props = getattr(inst, "properties", {}) or {}
            found.append(
                {
                    "name": _instance_label(inst),
                    "identifier": props.get("identifier"),
                    "port": getattr(inst, "port", None),
                    "addresses": [getattr(a, "full_ip", str(a)) for a in getattr(inst, "addresses", [])],
                }
            )
        return found

    # -- pairing ---------------------------------------------------------------
    async def pair_start(self, name: Optional[str] = None, timeout: float = 30.0) -> dict[str, Any]:
        """Start developer pairing. Returns once the Apple TV shows a PIN (or pairing ends)."""
        if self._pair and self._pair.thread.is_alive():
            raise DevToolsError("A developer pairing is already waiting for its PIN. Call developer_pair_finish.")
        pin_q: "queue.Queue[str]" = queue.Queue()
        status_q: "queue.Queue[tuple[str, Any]]" = queue.Queue()

        def run() -> None:
            try:
                asyncio.run(_pair_in_thread(name, pin_q, status_q))
            except BaseException as e:  # noqa: BLE001
                status_q.put(("error", f"{type(e).__name__}: {e}"))

        t = threading.Thread(target=run, name="devtools-pair", daemon=True)
        self._pair = _PairThread(thread=t, pin_q=pin_q, status_q=status_q)
        t.start()
        kind, value = await asyncio.to_thread(_get, status_q, timeout)
        if kind == "pin_needed":
            return {"status": "pin_required", "device": value, "message": "Enter the PIN shown on the Apple TV with developer_pair_finish."}
        if kind == "paired":
            return {"status": "paired", "device": value}
        raise DevToolsError(str(value))

    async def pair_finish(self, pin: str, timeout: float = 60.0) -> dict[str, Any]:
        if not self._pair or not self._pair.thread.is_alive():
            raise DevToolsError("No developer pairing is waiting for a PIN. Call developer_pair_start first.")
        self._pair.pin_q.put(pin.strip())
        kind, value = await asyncio.to_thread(_get, self._pair.status_q, timeout)
        self._pair = None
        if kind == "paired":
            await self.close()
            return {"status": "paired", "device": value}
        raise DevToolsError(str(value))

    # -- tunnel ---------------------------------------------------------------
    async def rsd(self) -> Any:
        async with self._lock:
            if self._rsd is not None:
                return self._rsd
            mode = self.mode
            if mode == "auto":
                mode = "userspace" if _remote_pairings() else ("native" if IS_DARWIN else "userspace")
            if mode == "userspace":
                pairings = _remote_pairings()
                serial = self.udid
                if serial is None:
                    if not pairings:
                        raise DevToolsError("No developer pairing with an Apple TV yet. " + SETUP_HINT)
                    if len(pairings) > 1:
                        ids = ", ".join(p["identifier"] for p in pairings)
                        raise DevToolsError(f"Several developer pairings ({ids}). Set APPLETV_MCP_DEV_UDID to one.")
                    serial = pairings[0]["identifier"]
                from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel

                tunnel = UserspaceRsdTunnel(serial=serial, remotepairing=True)
                try:
                    self._rsd = await asyncio.wait_for(tunnel.aopen(), 45)
                except Exception as e:
                    raise DevToolsError(
                        f"Could not open the developer tunnel to the Apple TV ({type(e).__name__}: {e}). "
                        "Check that it is awake and on the same network."
                    ) from e
                self._tunnel = tunnel
                if not _is_apple_tv(self._rsd):
                    kind = getattr(self._rsd, "product_type", "device")
                    await self.close()
                    self._rsd = None
                    raise DevToolsError(f"The developer pairing {serial} is a {kind}, not an Apple TV, so nothing was sent.")
            elif mode == "native":
                if not IS_DARWIN:
                    raise DevToolsError("The native tunnel only works on macOS.")
                from pymobiledevice3.remote.native_tunnel import establish_native_rsd

                # Never "the first device macOS has a tunnel to": that can be an iPhone. Pick an
                # Apple TV Xcode is paired with, and check what answered.
                serial = self.udid
                if serial is None:
                    tvs = await asyncio.to_thread(_xcode_apple_tvs)
                    if not tvs:
                        raise DevToolsError("Xcode isn't paired with an Apple TV, so there is no developer tunnel to one. " + SETUP_HINT)
                    if len(tvs) > 1:
                        names = ", ".join(f"{t['name']} ({t['udid']})" for t in tvs)
                        raise DevToolsError(f"Xcode is paired with several Apple TVs: {names}. Set APPLETV_MCP_DEV_UDID to one.")
                    serial = tvs[0]["udid"]
                try:
                    rsd = await asyncio.wait_for(establish_native_rsd(serial=serial), 45)
                except Exception as e:
                    raise DevToolsError(
                        f"Could not reach the Xcode-paired Apple TV {serial} through macOS ({type(e).__name__}: {e}). "
                        + SETUP_HINT
                    ) from e
                if not self.any_device and not _is_apple_tv(rsd):
                    try:
                        await rsd.close()
                    except Exception:  # noqa: BLE001
                        pass
                    raise DevToolsError(
                        f"The developer tunnel for {serial} reached a {getattr(rsd, 'product_type', 'device')}, not an Apple TV, so nothing was sent."
                    )
                self._rsd = rsd
            else:
                raise DevToolsError(f"Unknown APPLETV_MCP_TUNNEL '{self.mode}'. Use auto, userspace or native.")
            self._mode_used = mode
            return self._rsd

    async def close(self) -> None:
        try:
            await self._live.stop()
        except Exception:  # noqa: BLE001
            pass
        if self._tunnel is not None:
            try:
                await self._tunnel.aclose()
            except Exception:  # noqa: BLE001
                pass
        elif self._rsd is not None:
            try:
                await self._rsd.close()
            except Exception:  # noqa: BLE001
                pass
        self._tunnel = None
        self._rsd = None
        self._mode_used = None

    async def mount_developer_image(self) -> str:
        from pymobiledevice3.services.mobile_image_mounter import auto_mount

        rsd = await self.rsd()
        await auto_mount(rsd)
        self._mounted_checked = True
        return "Developer Disk Image is mounted."

    # -- capture -----------------------------------------------------------------
    async def screenshot(self) -> bytes:
        """PNG bytes of the Apple TV screen."""
        try:
            return await self._screenshot_once()
        except DevToolsError:
            raise
        except Exception as first:  # noqa: BLE001
            if self.auto_mount and not self._mounted_checked:
                log.info("Screenshot failed (%s); mounting the Developer Disk Image and retrying", first)
                try:
                    await self.mount_developer_image()
                except Exception as e:  # noqa: BLE001
                    raise DevToolsError(
                        f"Screenshot failed ({type(first).__name__}: {first}) and mounting the Developer Disk "
                        f"Image failed too ({type(e).__name__}: {e})."
                    ) from e
                return await self._screenshot_once()
            if _looks_disconnected(first):
                await self.close()
                return await self._screenshot_once()
            raise DevToolsError(f"Screenshot failed: {type(first).__name__}: {first}") from first

    async def _screenshot_once(self) -> bytes:
        rsd = await self.rsd()
        errors = []
        try:
            from pymobiledevice3.remote.core_device.screen_capture_service import ScreenCaptureService

            async with ScreenCaptureService(rsd) as svc:
                resp = await svc.capture_screenshot()
            return bytes(resp["image"])
        except Exception as e:  # noqa: BLE001
            errors.append(e)
            log.info("CoreDevice screen capture failed: %s", e)
        try:
            from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
            from pymobiledevice3.services.dvt.instruments.screenshot import Screenshot

            async with DvtProvider(rsd) as dvt, Screenshot(dvt) as shot:
                return await shot.get_screenshot()
        except Exception as e:  # noqa: BLE001
            errors.append(e)
        raise errors[-1]

    async def button(self, usage_page: int, usage_code: int, hold: float = 0.05) -> str:
        """Press a HID button through CoreDevice's remote HID service, as Xcode's Device Hub does."""
        from pymobiledevice3.remote.core_device.hid_service import (
            HID_BUTTON_STATE_DOWN,
            HID_BUTTON_STATE_UP,
            IndigoHIDService,
        )

        rsd = await self.rsd()
        try:
            async with IndigoHIDService(rsd) as hid:
                await hid.send_button(usage_page, usage_code, HID_BUTTON_STATE_DOWN)
                await asyncio.sleep(max(0.02, hold))
                await hid.send_button(usage_page, usage_code, HID_BUTTON_STATE_UP)
        except Exception as e:  # noqa: BLE001
            if self.auto_mount and not self._mounted_checked:
                await self.mount_developer_image()
                return await self.button(usage_page, usage_code, hold)
            raise DevToolsError(f"HID button failed: {type(e).__name__}: {e}") from e
        return f"pressed 0x{usage_page:02X}/0x{usage_code:02X}"

    async def probe(self, try_screenshot: bool = True, try_button: bool = False) -> dict[str, Any]:
        """Report which Device Hub (CoreDevice) services this Apple TV offers and which ones answer.

        Read-only unless try_button is set (then it presses the Menu button once through HID).
        """
        report: dict[str, Any] = {"steps": []}

        def step(name: str, ok: bool, detail: Any = None) -> None:
            report["steps"].append({"step": name, "ok": ok, **({"detail": detail} if detail is not None else {})})

        try:
            rsd = await self.rsd()
            step("tunnel", True, self._mode_used)
        except Exception as e:  # noqa: BLE001
            step("tunnel", False, f"{type(e).__name__}: {e}")
            return report
        props = (rsd.peer_info or {}).get("Properties", {})
        services = sorted((rsd.peer_info or {}).get("Services", {}).keys())
        report["device"] = {
            "product_type": rsd.product_type,
            "os_version": props.get("OSVersion"),
            "build": props.get("BuildVersion"),
        }
        report["service_count"] = len(services)
        interesting = [
            "com.apple.coredevice.screencaptureservice",
            "com.apple.coredevice.displayservice",
            "com.apple.coredevice.hid.indigo",
            "com.apple.coredevice.hid.universalhidservice",
            "com.apple.coredevice.deviceinfo",
            "com.apple.coredevice.appservice",
            "com.apple.instruments.dtservicehub",
            "com.apple.mobile.mobile_image_mounter.shim.remote",
            "com.apple.dt.testmanagerd.remote.automation",
        ]
        report["key_services"] = {name: name in services for name in interesting}
        report["all_services"] = services
        if not any(report["key_services"][n] for n in interesting[:4]):
            report["note"] = "Developer services are missing; they appear once the Developer Disk Image is mounted."
            try:
                await self.mount_developer_image()
                step("mount_developer_image", True)
                await self.close()
                rsd = await self.rsd()
                services = sorted((rsd.peer_info or {}).get("Services", {}).keys())
                report["key_services"] = {name: name in services for name in interesting}
                report["all_services"] = services
            except Exception as e:  # noqa: BLE001
                step("mount_developer_image", False, f"{type(e).__name__}: {e}")
        try:
            from pymobiledevice3.remote.core_device.device_info import DeviceInfoService

            async with DeviceInfoService(rsd) as info:
                step("display_info", True, await info.get_display_info())
        except Exception as e:  # noqa: BLE001
            step("display_info", False, f"{type(e).__name__}: {e}")
        try:
            from pymobiledevice3.remote.core_device.display_service import DisplayService

            async with DisplayService(rsd) as disp:
                step("live_stream_support", True, await disp.get_media_support_info())
                step("live_stream_server", True, await disp.get_media_stream_server_status())
        except Exception as e:  # noqa: BLE001
            step("live_stream_support", False, f"{type(e).__name__}: {e}")
        try:
            step("developer_mode", True, await rsd.get_developer_mode_status())
        except Exception as e:  # noqa: BLE001
            step("developer_mode", False, f"{type(e).__name__}: {e}")
        if try_screenshot:
            try:
                png = await self._screenshot_once()
                step("screenshot", True, f"{len(png)} bytes")
            except Exception as e:  # noqa: BLE001
                step("screenshot", False, f"{type(e).__name__}: {e}")
            try:
                png = await asyncio.wait_for(self._live.frame(rsd), 60)
                step("live_picture", True, f"{len(png)} bytes")
            except Exception as e:  # noqa: BLE001
                step("live_picture", False, f"{type(e).__name__}: {e}")
            finally:
                await self._live.stop()
        try:
            step("remote_automation", True, await self.remote_automation_probe())
        except Exception as e:  # noqa: BLE001
            step("remote_automation", False, f"{type(e).__name__}: {e}")
        if try_button:
            try:
                step("hid_menu_button", True, await self.button(0x0C, 0x40))
            except Exception as e:  # noqa: BLE001
                step("hid_menu_button", False, f"{type(e).__name__}: {e}")
        return report

    async def os_version(self) -> Optional[str]:
        rsd = await self.rsd()
        return (rsd.peer_info or {}).get("Properties", {}).get("OSVersion")

    async def live_frame(self) -> bytes:
        """PNG of the newest frame from Device Hub's live stream (tvOS/iOS 27+)."""
        rsd = await self.rsd()
        try:
            return await self._live.frame(rsd)
        except Exception as e:  # noqa: BLE001
            if self.auto_mount and not self._mounted_checked:
                await self.mount_developer_image()
                return await self._live.frame(await self.rsd())
            raise DevToolsError(f"Live picture failed: {type(e).__name__}: {e}") from e

    async def live_stop(self) -> str:
        await self._live.stop()
        return "stopped"

    async def developer_mode(self, action: str = "status") -> dict[str, Any]:
        """Read Developer Mode, reveal its switch in Settings, or turn it on (the device restarts)."""
        rsd = await self.rsd()
        out: dict[str, Any] = {}
        try:
            out["enabled"] = await rsd.get_developer_mode_status()
        except Exception as e:  # noqa: BLE001
            out["status_error"] = f"{type(e).__name__}: {e}"
        if action == "status":
            return out
        from pymobiledevice3.services.amfi import AmfiService

        amfi = AmfiService(rsd)
        if action == "reveal":
            await amfi.reveal_developer_mode_option_in_ui()
            out["result"] = "The Developer Mode switch is now shown in Settings > Privacy & Security."
        elif action == "enable":
            await amfi.enable_developer_mode()
            out["result"] = "Developer Mode was turned on; the device restarts and may ask to confirm."
            await self.close()
        else:
            raise DevToolsError("action must be status, reveal or enable")
        return out

    async def remote_automation_probe(self) -> dict[str, Any]:
        """Experimental: talk to testmanagerd's remote automation service (DDI, iOS/tvOS 17+).

        The protocol is not public. This opens the service and tries the session-start calls that
        research found in testmanagerd, reporting what the device answers. It sends no input.
        """
        from pymobiledevice3.dtx_service_provider import DtxServiceProvider

        class RemoteAutomationProvider(DtxServiceProvider):
            SERVICE_NAME = "com.apple.dt.testmanagerd.remote.automation"
            RSD_SERVICE_NAME = "com.apple.dt.testmanagerd.remote.automation"

        rsd = await self.rsd()
        report: dict[str, Any] = {"service": RemoteAutomationProvider.RSD_SERVICE_NAME}
        services = (rsd.peer_info or {}).get("Services", {})
        report["offered"] = RemoteAutomationProvider.RSD_SERVICE_NAME in services
        if not report["offered"]:
            report["note"] = "Not offered. Mount the Developer Disk Image (mount_developer_image) and try again."
            return report
        attempts = []
        channels = [
            "dtxproxy:XCTDRemoteAutomationClient:XCTDRemoteAutomationSession",
            "dtxproxy:XCTRemoteAutomationClient:XCTDRemoteAutomationSession",
            "XCTDRemoteAutomationSession",
            "dtxproxy:XCTestManager_IDEInterface:XCTDRemoteAutomationSession",
        ]
        calls = [
            ("_XCTD_beginSessionWithClientProtocolVersion:", (1,)),
            ("_XCTD_beginSessionWithClientProtocolVersion:", (36,)),
            ("_XCTD_requestUnsupportedBundleIdentifiersForAutomationSessions", ()),
        ]
        try:
            async with RemoteAutomationProvider(rsd) as provider:
                report["connected"] = True
                for ident in channels:
                    try:
                        chan = await asyncio.wait_for(provider.dtx.open_channel(ident), 10)
                    except Exception as e:  # noqa: BLE001
                        attempts.append({"channel": ident, "open": False, "error": f"{type(e).__name__}: {e}"})
                        continue
                    entry: dict[str, Any] = {"channel": ident, "open": True, "calls": []}
                    for method, args in calls:
                        try:
                            res = await asyncio.wait_for(chan.invoke(method, *args), 10)
                            entry["calls"].append({"method": method, "args": list(args), "result": repr(res)[:500]})
                        except Exception as e:  # noqa: BLE001
                            entry["calls"].append({"method": method, "args": list(args), "error": f"{type(e).__name__}: {e}"[:500]})
                    attempts.append(entry)
        except Exception as e:  # noqa: BLE001
            report["connected"] = False
            report["error"] = f"{type(e).__name__}: {e}"
        report["attempts"] = attempts
        return report

    async def foreground(self) -> dict[str, Any]:
        """Running apps from the developer process list, with the ones it marks as in front."""
        from pymobiledevice3.services.dvt.instruments.device_info import DeviceInfo
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider

        rsd = await self.rsd()
        async with DvtProvider(rsd) as dvt, DeviceInfo(dvt) as info:
            procs = await info.proclist()
        apps = [p for p in procs if p.get("isApplication")]

        def brief(p: dict[str, Any]) -> dict[str, Any]:
            return {k: p.get(k) for k in ("name", "realAppName", "bundleIdentifier", "pid") if p.get(k) is not None}

        front = [brief(p) for p in apps if p.get("foregroundRunning")]
        return {
            "foreground": front,
            "running_apps": [brief(p) for p in apps][:60],
            "fields": sorted({k for p in apps for k in p})[:40],
        }

    async def _walk_elements(self, ax: Any, limit: int, seconds: float, want: Optional[str] = None) -> tuple[list[dict[str, Any]], Any]:
        found: list[dict[str, Any]] = []
        hit: Any = None
        wanted = (want or "").casefold()

        async def walk() -> None:
            nonlocal hit
            async for focus in ax.iter_elements():
                el = focus.element
                item = {"label": focus.caption, "spoken": focus.spoken_description}
                if el is not None:
                    item["role"] = el.role_description
                found.append(item)
                if wanted and el is not None and wanted in " ".join(str(v) for v in item.values() if v).casefold():
                    hit = el
                    return
                if len(found) >= limit:
                    return

        try:
            await asyncio.wait_for(walk(), seconds)
        except (asyncio.TimeoutError, TimeoutError):
            pass
        return found, hit

    async def ui_elements(self, limit: int = 80, seconds: float = 30) -> list[dict[str, Any]]:
        """The foreground app's accessibility elements in focus order, as VoiceOver would read them."""
        from pymobiledevice3.services.accessibilityaudit import AccessibilityAudit

        rsd = await self.rsd()
        async with AccessibilityAudit(rsd) as ax:
            found, _ = await self._walk_elements(ax, limit, seconds)
        return found

    async def press_element(self, text: str, limit: int = 120, seconds: float = 40) -> dict[str, Any]:
        """Activates the first element whose label contains text, as VoiceOver's double tap does."""
        from pymobiledevice3.services.accessibilityaudit import AccessibilityAudit

        rsd = await self.rsd()
        async with AccessibilityAudit(rsd) as ax:
            found, hit = await self._walk_elements(ax, limit, seconds, want=text)
            if hit is None:
                raise DevToolsError(f"No element labelled '{text}' among the {len(found)} read: " + ", ".join(str(f.get("label")) for f in found[:30]))
            await ax.perform_press(hit.identifier)
        return {"pressed": found[-1]}

    def has_setup(self) -> bool:
        if self.mode == "native" or self._mode_used is not None:
            return True
        if self.mode == "auto" and IS_DARWIN:
            return True
        try:
            return bool(_remote_pairings())
        except Exception:  # noqa: BLE001
            return False

    async def record(self, seconds: float, path: Path, codec: str = "hevc") -> dict[str, Any]:
        from pymobiledevice3.remote.core_device.screen_capture_service import ScreenCaptureService

        rsd = await self.rsd()
        async with ScreenCaptureService(rsd) as svc:
            rec_id = await svc.start_screen_recording(codec=codec)
            await asyncio.sleep(seconds)
            rec = await svc.stop_screen_recording(rec_id)
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open("wb") as f:
                async for chunk in rec.generator:
                    f.write(chunk)
        return {"path": str(path), "codec": rec.codec, "duration": rec.duration, "bytes": path.stat().st_size}


def _looks_disconnected(e: BaseException) -> bool:
    text = f"{type(e).__name__} {e}".lower()
    return any(w in text for w in ("connection", "terminated", "reset", "broken pipe", "eof"))


def _get(q: "queue.Queue[Any]", timeout: float) -> Any:
    try:
        return q.get(timeout=timeout)
    except queue.Empty:
        return ("error", f"Timed out after {timeout:.0f}s waiting for the Apple TV.")


async def _pair_in_thread(name: Optional[str], pin_q: "queue.Queue[str]", status_q: "queue.Queue[tuple[str, Any]]") -> None:
    """Runs pymobiledevice3's network pairing on its own loop.

    pymobiledevice3 asks for the tvOS PIN with input(); here input() is replaced,
    for this module only, by a wait on pin_q, which the MCP tool fills.
    """
    import pymobiledevice3.remote.tunnel_service as ts
    from pymobiledevice3.bonjour import browse_remotepairing_manual_pairing
    from pymobiledevice3.exceptions import RemotePairingCompletedError
    from pymobiledevice3.remote.tunnel_service import RemotePairingManualPairingService

    instances = await browse_remotepairing_manual_pairing(timeout=4.0)
    devices: dict[str, dict[str, Any]] = {}
    for inst in instances:
        props = getattr(inst, "properties", {}) or {}
        ident = props.get("identifier")
        if not ident:
            continue
        label = _instance_label(inst)
        if name and name.lower() not in str(label).lower() and name.lower() != ident.lower():
            continue
        d = devices.setdefault(ident, {"name": label, "port": inst.port, "addresses": []})
        for a in getattr(inst, "addresses", []):
            d["addresses"].append(getattr(a, "full_ip", str(a)))
    if not devices:
        status_q.put((
            "error",
            "No Apple TV is offering developer pairing. On the Apple TV open Settings > Remotes and Devices > "
            "Remote App and Devices and keep that screen open, then try again.",
        ))
        return
    if len(devices) > 1:
        names = ", ".join(f"{d['name']} ({i})" for i, d in devices.items())
        status_q.put(("error", f"Several Apple TVs are offering pairing: {names}. Pass `name`."))
        return
    ident, dev = next(iter(devices.items()))
    label = str(dev["name"])

    def fake_input(prompt: str = "") -> str:
        status_q.put(("pin_needed", label))
        try:
            return pin_q.get(timeout=300)
        except queue.Empty:
            raise TimeoutError("No PIN was entered within 5 minutes") from None

    original = getattr(ts, "input", None)
    ts.input = fake_input  # module global shadows builtins.input for this module
    try:
        last_err: Optional[BaseException] = None
        for address in sorted(dev["addresses"], key=lambda a: a.startswith("fe80")):
            service = RemotePairingManualPairingService(ident, address, dev["port"])
            try:
                await service.open_stream()
            except (OSError, asyncio.TimeoutError) as e:
                last_err = e
                continue
            async with service:
                try:
                    await service.connect(autopair=True)
                except RemotePairingCompletedError:
                    pass
            status_q.put(("paired", label))
            return
        status_q.put(("error", f"Could not reach {label}: {last_err}"))
    finally:
        if original is None:
            try:
                del ts.input
            except AttributeError:
                pass
        else:
            ts.input = original
