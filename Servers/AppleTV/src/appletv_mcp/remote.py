"""Remote-app layer: everything the Siri Remote and the iOS Remote app can do.

Built on pyatv (https://github.com/postlund/pyatv), which speaks the Companion,
AirPlay/MRP and RAOP protocols that Apple's own Remote app uses. Credentials are
kept in pyatv's standard file (~/.pyatv.conf), so pairings made with pyatv's
`atvremote` CLI work here too.
"""

from __future__ import annotations

import asyncio
import logging
import os
from dataclasses import dataclass, field
from typing import Any, Optional

import pyatv
from pyatv import const, exceptions
from pyatv.const import InputAction, Protocol
from pyatv.interface import AppleTV, BaseConfig, DeviceListener, Playing
from pyatv.storage.file_storage import FileStorage

log = logging.getLogger(__name__)

# Buttons the server accepts, mapped to pyatv RemoteControl method names.
# Names follow the Siri Remote where possible, with common aliases.
BUTTONS: dict[str, str] = {
    "up": "up",
    "down": "down",
    "left": "left",
    "right": "right",
    "select": "select",
    "ok": "select",
    "center": "select",
    "click": "select",
    "menu": "menu",
    "back": "menu",
    "home": "home",
    "tv": "home",
    "top_menu": "top_menu",
    "play_pause": "play_pause",
    "playpause": "play_pause",
    "play": "play",
    "pause": "pause",
    "stop": "stop",
    "next": "next",
    "previous": "previous",
    "skip_forward": "skip_forward",
    "skip_backward": "skip_backward",
    "volume_up": "volume_up",
    "volume_down": "volume_down",
    "channel_up": "channel_up",
    "channel_down": "channel_down",
    "guide": "guide",
    "control_center": "control_center",
    "screensaver": "screensaver",
    "suspend": "power_off",
    "sleep": "power_off",
    "power_off": "power_off",
    "wakeup": "power_on",
    "wake": "power_on",
    "power_on": "power_on",
}

# Buttons whose pyatv method takes an InputAction (single, double, hold).
ACTION_BUTTONS = {"up", "down", "left", "right", "select", "menu", "home"}

ACTIONS: dict[str, InputAction] = {
    "single": InputAction.SingleTap,
    "tap": InputAction.SingleTap,
    "double": InputAction.DoubleTap,
    "hold": InputAction.Hold,
    "long": InputAction.Hold,
}

PROTOCOLS: dict[str, Protocol] = {
    "companion": Protocol.Companion,
    "airplay": Protocol.AirPlay,
    "mrp": Protocol.MRP,
    "raop": Protocol.RAOP,
    "dmap": Protocol.DMAP,
}


class RemoteError(Exception):
    """A failure with a message meant for the agent."""


async def send_button(atv: Any, name: str, action: InputAction = InputAction.SingleTap) -> None:
    """Send one normalized button to a connected device."""
    if name == "power_off":
        await atv.power.turn_off()
        return
    if name == "power_on":
        await atv.power.turn_on()
        return
    method = getattr(atv.remote_control, name)
    if name in ACTION_BUTTONS:
        await method(action)
    else:
        await method()


def normalize_button(name: str) -> str:
    key = name.strip().lower().replace("-", "_").replace(" ", "_")
    if key not in BUTTONS:
        raise RemoteError(
            f"Unknown button '{name}'. Known buttons: {', '.join(sorted(set(BUTTONS)))}"
        )
    return BUTTONS[key]


def normalize_action(action: str) -> InputAction:
    key = action.strip().lower()
    if key not in ACTIONS:
        raise RemoteError(f"Unknown action '{action}'. Use single, double or hold.")
    return ACTIONS[key]


def match_app(apps: list[tuple[str, str]], query: str) -> Optional[tuple[str, str]]:
    """Find an app by bundle id or by name, from most to least exact.

    `apps` is a list of (name, bundle_id). Returns None when nothing matches and
    raises RemoteError when a loose match is ambiguous.
    """
    q = query.strip().lower()
    for name, bid in apps:
        if bid.lower() == q:
            return name, bid
    for name, bid in apps:
        if (name or "").lower() == q:
            return name, bid
    starts = [(n, b) for n, b in apps if (n or "").lower().startswith(q)]
    if len(starts) == 1:
        return starts[0]
    contains = [(n, b) for n, b in apps if q in (n or "").lower() or q in b.lower()]
    if len(contains) == 1:
        return contains[0]
    candidates = starts or contains
    if candidates:
        listed = ", ".join(f"{n} ({b})" for n, b in candidates[:10])
        raise RemoteError(f"'{query}' matches several apps: {listed}. Be more specific.")
    return None


def app_data_dir() -> str:
    """The server's own folder for pairings and state, never pyatv's generic ~/.pyatv.conf."""
    base = os.environ.get("APPLE_DEVICE_MCP_DATA") or os.path.join(
        os.path.expanduser("~"), "Library", "Application Support", "apple-device-mcp")
    return os.path.join(base, "appletv")


def default_storage_path() -> str:
    return os.path.join(app_data_dir(), "pyatv.conf")


def device_summary(conf: BaseConfig, storage_has: set[str] | None = None) -> dict[str, Any]:
    info = conf.device_info
    services = []
    for s in conf.services:
        services.append(
            {
                "protocol": s.protocol.name.lower(),
                "port": s.port,
                "pairing": s.pairing.name,
                "has_credentials": bool(s.credentials),
                "requires_password": s.requires_password,
            }
        )
    return {
        "name": conf.name,
        "identifier": conf.identifier,
        "address": str(conf.address),
        "model": info.model_str,
        "os": info.operating_system.name,
        "os_version": info.version,
        "mac": info.mac,
        "deep_sleep": conf.deep_sleep,
        "services": services,
    }


def playing_summary(p: Playing) -> dict[str, Any]:
    out: dict[str, Any] = {
        "device_state": p.device_state.name,
        "media_type": p.media_type.name,
    }
    for attr in (
        "title",
        "artist",
        "album",
        "genre",
        "series_name",
        "season_number",
        "episode_number",
        "position",
        "total_time",
        "content_identifier",
    ):
        val = getattr(p, attr, None)
        if val not in (None, ""):
            out[attr] = val
    for attr in ("shuffle", "repeat"):
        val = getattr(p, attr, None)
        if val is not None:
            out[attr] = val.name
    return out


@dataclass
class _PairingSession:
    handler: Any
    conf: BaseConfig
    protocol: Protocol


class _Listener(DeviceListener):
    def __init__(self, manager: "RemoteManager", key: str) -> None:
        self.manager = manager
        self.key = key

    def connection_lost(self, exception: Exception) -> None:
        log.warning("Connection to %s lost: %s", self.key, exception)
        self.manager._connections.pop(self.key, None)

    def connection_closed(self) -> None:
        self.manager._connections.pop(self.key, None)


@dataclass
class RemoteManager:
    """Finds, pairs with and keeps connections to Apple TVs."""

    scan_timeout: float = 5.0
    default_device: Optional[str] = field(default_factory=lambda: os.environ.get("APPLETV_MCP_DEVICE"))
    hosts: list[str] = field(
        default_factory=lambda: [h for h in os.environ.get("APPLETV_MCP_HOSTS", "").split(",") if h.strip()]
    )
    storage_path: Optional[str] = field(default_factory=lambda: os.environ.get("APPLETV_MCP_STORAGE") or default_storage_path())

    def __post_init__(self) -> None:
        self._storage: Optional[FileStorage] = None
        self._configs: dict[str, BaseConfig] = {}
        self._connections: dict[str, AppleTV] = {}
        self._pairing: Optional[_PairingSession] = None
        self._lock = asyncio.Lock()

    # -- storage -----------------------------------------------------------
    async def storage(self) -> FileStorage:
        if self._storage is None:
            loop = asyncio.get_running_loop()
            if self.storage_path:
                path = os.path.expanduser(self.storage_path)
                os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
                self._storage = FileStorage(path, loop)
            else:
                self._storage = FileStorage.default_storage(loop)
            await self._storage.load()
        return self._storage

    # -- discovery ---------------------------------------------------------
    async def scan(self, timeout: Optional[float] = None, identifier: Optional[str] = None) -> list[BaseConfig]:
        loop = asyncio.get_running_loop()
        kwargs: dict[str, Any] = {"timeout": timeout or self.scan_timeout, "storage": await self.storage()}
        if self.hosts:
            kwargs["hosts"] = self.hosts
        if identifier:
            kwargs["identifier"] = identifier
        confs = await pyatv.scan(loop, **kwargs)
        for c in confs:
            if c.identifier:
                self._configs[c.identifier] = c
        return list(confs)

    @staticmethod
    def _matches(conf: BaseConfig, query: str) -> bool:
        q = query.strip().lower()
        if q in (i.lower() for i in conf.all_identifiers):
            return True
        if str(conf.address) == q:
            return True
        return conf.name.lower() == q

    async def resolve(self, device: Optional[str] = None) -> BaseConfig:
        """Pick the device the caller means, scanning when needed."""
        query = device or self.default_device
        candidates = list(self._configs.values())
        if query:
            found = [c for c in candidates if self._matches(c, query)]
            if not found:
                confs = await self.scan()
                found = [c for c in confs if self._matches(c, query)]
                if not found:
                    loose = [c for c in confs if query.lower() in c.name.lower()]
                    if len(loose) == 1:
                        found = loose
            if not found:
                raise RemoteError(f"No Apple TV, HomePod or AirPlay speaker named or identified as '{query}' was found on the network.")
            return found[0]
        if not candidates:
            candidates = await self.scan()
        tvs = [c for c in candidates if c.device_info.operating_system == const.OperatingSystem.TvOS]
        pool = tvs or candidates
        if len(pool) == 1:
            return pool[0]
        if not pool:
            raise RemoteError(
                "No Apple TV was found. Check that the Apple TV is awake and on the same network as this Mac. "
                "If mDNS is blocked, set APPLETV_MCP_HOSTS to its IP address."
            )
        names = ", ".join(f"{c.name} ({c.identifier})" for c in pool)
        raise RemoteError(f"Several devices found: {names}. Pass `device`, or set APPLETV_MCP_DEVICE.")

    # -- connections -------------------------------------------------------
    async def connect(self, device: Optional[str] = None) -> AppleTV:
        async with self._lock:
            conf = await self.resolve(device)
            key = conf.identifier or str(conf.address)
            atv = self._connections.get(key)
            if atv is not None:
                return atv
            if not any(s.credentials for s in conf.services if s.protocol in (Protocol.Companion, Protocol.AirPlay, Protocol.MRP)):
                log.info("No stored credentials for %s; connecting with what is available", conf.name)
            loop = asyncio.get_running_loop()
            try:
                atv = await pyatv.connect(conf, loop, storage=await self.storage())
            except exceptions.AuthenticationError as e:
                raise RemoteError(
                    f"{conf.name} refused the connection ({e}). Pair first with pair_start/pair_finish."
                ) from e
            atv.listener = _Listener(self, key)
            self._connections[key] = atv
            return atv

    async def close(self) -> None:
        for atv in list(self._connections.values()):
            tasks = atv.close()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
        self._connections.clear()
        if self._pairing:
            await self._pairing.handler.close()
            self._pairing = None

    def drop(self, device_key: str) -> None:
        self._connections.pop(device_key, None)

    # -- pairing -----------------------------------------------------------
    async def pair_start(self, device: Optional[str], protocol: str) -> dict[str, Any]:
        proto = PROTOCOLS.get(protocol.strip().lower())
        if proto is None:
            raise RemoteError(f"Unknown protocol '{protocol}'. Use companion, airplay, mrp or raop.")
        conf = await self.resolve(device)
        if conf.get_service(proto) is None:
            have = ", ".join(s.protocol.name.lower() for s in conf.services)
            raise RemoteError(f"{conf.name} does not offer {protocol}. It offers: {have}.")
        if self._pairing:
            await self._pairing.handler.close()
            self._pairing = None
        loop = asyncio.get_running_loop()
        handler = await pyatv.pair(conf, proto, loop, storage=await self.storage(), name="apple-device-mcp")
        await handler.begin()
        self._pairing = _PairingSession(handler=handler, conf=conf, protocol=proto)
        if handler.device_provides_pin:
            return {
                "status": "pin_required",
                "device": conf.name,
                "protocol": proto.name.lower(),
                "message": f"A PIN is now shown on {conf.name}. Call pair_finish with that PIN.",
            }
        return {
            "status": "pin_on_client",
            "device": conf.name,
            "protocol": proto.name.lower(),
            "message": "This protocol wants the PIN entered on the TV. Call pair_finish with any 4-digit PIN, "
            "then type the same PIN on the TV when it asks.",
        }

    async def pair_finish(self, pin: Optional[str]) -> dict[str, Any]:
        session = self._pairing
        if session is None:
            raise RemoteError("No pairing in progress. Call pair_start first.")
        try:
            if pin:
                session.handler.pin(pin.strip())
            await session.handler.finish()
            paired = session.handler.has_paired
        except Exception as e:  # noqa: BLE001
            text = str(e).lower()
            if "not connected" in text or "connection" in text and ("lost" in text or "closed" in text):
                raise RemoteError(
                    f"The Apple TV ended the pairing before the PIN arrived ({type(e).__name__}: {e}). That happens when its "
                    "PIN screen is closed, for example with Back on the remote. Run pair_start again and send the new PIN."
                ) from e
            if "authentication" in text or isinstance(e, exceptions.AuthenticationError):
                raise RemoteError(f"The Apple TV turned the PIN down ({e}). Run pair_start again and send the PIN it shows.") from e
            raise
        finally:
            await session.handler.close()
            self._pairing = None
        if not paired:
            raise RemoteError("Pairing did not complete. Check the PIN and try pair_start again.")
        storage = await self.storage()
        await storage.save()
        # Forget cached config and connection so the new credentials are used.
        key = session.conf.identifier or str(session.conf.address)
        atv = self._connections.pop(key, None)
        if atv is not None:
            atv.close()
        self._configs.pop(key, None)
        return {"status": "paired", "device": session.conf.name, "protocol": session.protocol.name.lower()}
