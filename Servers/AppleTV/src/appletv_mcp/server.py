"""The MCP server: tools to see and control an Apple TV."""

from __future__ import annotations

import asyncio
import functools
import logging
import os
import time
from pathlib import Path
from typing import Any, Literal, Optional

from mcp.server.mcpserver import Image, MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from pyatv import const
from pyatv.const import FeatureName, FeatureState, TouchAction

from . import __version__, images, quicktime
from .devtools import DevTools, DevToolsError
from .remote import (
    ACTION_BUTTONS,
    RemoteError,
    RemoteManager,
    device_summary,
    match_app,
    normalize_action,
    normalize_button,
    playing_summary,
)

log = logging.getLogger(__name__)

INSTRUCTIONS = """\
Controls an Apple TV on the local network the way the Siri Remote and the iOS Remote app do,
and sees its screen the way Xcode and QuickTime do.

Typical loop: screenshot -> press/press_sequence/type_text/open_app -> screenshot again.
First use: discover, then pair_start + pair_finish for "companion" (buttons, apps, typing, power)
and "airplay" (now playing). Screenshots need developer_pair_start + developer_pair_finish once,
or an Apple TV paired in Xcode. Each pairing shows a PIN on the TV that the user reads out.
Navigation on tvOS is focus-based: move with up/down/left/right, activate with select, go back with menu.
"""

remote = RemoteManager()
devtools = DevTools()
mcp = MCPServer(name="appletv", version=__version__, instructions=INSTRUCTIONS)

SCREENSHOT_BACKEND = os.environ.get("APPLETV_MCP_SCREENSHOT", "auto").lower()


def tool(*dargs: Any, **dkwargs: Any):
    """Register a tool and turn expected failures into readable tool errors."""

    def wrap(fn):
        @functools.wraps(fn)
        async def inner(*args: Any, **kwargs: Any):
            try:
                return await fn(*args, **kwargs)
            except ToolError:
                raise
            except (RemoteError, DevToolsError, quicktime.QuickTimeError, ValueError) as e:
                raise ToolError(str(e)) from e
            except Exception as e:  # noqa: BLE001
                log.exception("Tool %s failed", fn.__name__)
                raise ToolError(f"{type(e).__name__}: {e}") from e

        return mcp.tool(*dargs, **dkwargs)(inner)

    return wrap


# --------------------------------------------------------------------------- discovery & pairing


@tool()
async def discover(timeout: float = 5.0) -> dict[str, Any]:
    """Scan the local network for Apple TVs (and other AirPlay devices) and show which protocols are paired."""
    confs = await remote.scan(timeout=timeout)
    return {"devices": [device_summary(c) for c in confs]}


@tool()
async def pair_start(protocol: Literal["companion", "airplay", "mrp", "raop"] = "companion", device: Optional[str] = None) -> dict[str, Any]:
    """Start pairing with the Apple TV for one protocol. The TV then shows a PIN; ask the user for it and call pair_finish.

    Pair "companion" for buttons, apps, typing and power, and "airplay" for now-playing info and media keys.
    """
    return await remote.pair_start(device, protocol)


@tool()
async def pair_finish(pin: str) -> dict[str, Any]:
    """Finish the pairing started by pair_start with the PIN shown on the TV. Credentials are saved for next time."""
    return await remote.pair_finish(pin)


# --------------------------------------------------------------------------- state


@tool()
async def status(device: Optional[str] = None) -> dict[str, Any]:
    """What the Apple TV is doing: power, foreground app, now playing, volume, keyboard focus and available features."""
    atv = await remote.connect(device)
    conf = await remote.resolve(device)
    info = atv.device_info
    out: dict[str, Any] = {
        "device": {"name": conf.name, "identifier": conf.identifier, "model": info.model_str, "os_version": info.version}
    }
    feats = atv.features
    def avail(f: FeatureName) -> bool:
        try:
            return feats.get_feature(f).state == FeatureState.Available
        except Exception:  # noqa: BLE001
            return False
    try:
        out["power"] = atv.power.power_state.name if avail(FeatureName.PowerState) else "unknown"
    except Exception:  # noqa: BLE001
        out["power"] = "unknown"
    try:
        app = atv.metadata.app
        out["app"] = {"name": app.name, "bundle_id": app.identifier} if app else None
    except Exception:  # noqa: BLE001
        out["app"] = None
    try:
        out["now_playing"] = playing_summary(await atv.metadata.playing())
    except Exception as e:  # noqa: BLE001
        out["now_playing"] = {"unavailable": str(e)}
    try:
        out["volume"] = atv.audio.volume if avail(FeatureName.Volume) else None
    except Exception:  # noqa: BLE001
        out["volume"] = None
    try:
        out["keyboard"] = atv.keyboard.text_focus_state.name
    except Exception:  # noqa: BLE001
        out["keyboard"] = "Unknown"
    out["available_features"] = sorted(
        f.name for f, i in feats.all_features().items() if i.state == FeatureState.Available
    )
    return out


@tool(structured_output=False)
async def now_playing(device: Optional[str] = None, include_artwork: bool = False) -> list[Any]:
    """Now-playing metadata (title, app, position, state). Optionally include the artwork image."""
    atv = await remote.connect(device)
    playing = await atv.metadata.playing()
    data = playing_summary(playing)
    app = atv.metadata.app
    if app:
        data["app"] = {"name": app.name, "bundle_id": app.identifier}
    result: list[Any] = [data]
    if include_artwork:
        art = await atv.metadata.artwork(width=512)
        if art and art.bytes:
            fmt = "png" if "png" in (art.mimetype or "") else "jpeg"
            result.append(Image(data=art.bytes, format=fmt))
    return result


# --------------------------------------------------------------------------- remote buttons


@tool()
async def press(
    button: str,
    action: Literal["single", "double", "hold"] = "single",
    repeat: int = 1,
    delay: float = 0.15,
    device: Optional[str] = None,
) -> str:
    """Press a Siri Remote button.

    Buttons: up, down, left, right, select, menu (back), home (TV button), top_menu, play_pause, play, pause,
    stop, next, previous, skip_forward, skip_backward, volume_up, volume_down, channel_up, channel_down,
    guide, control_center, screensaver, suspend (sleep), wakeup. `action` applies to the d-pad, select,
    menu and home (hold home = app switcher hint; hold select = context menu).
    """
    name = normalize_button(button)
    act = normalize_action(action)
    if repeat < 1 or repeat > 50:
        raise ValueError("repeat must be between 1 and 50")
    atv = await remote.connect(device)
    rc = atv.remote_control
    method = getattr(rc, name)
    for i in range(repeat):
        if name in ACTION_BUTTONS:
            await method(act)
        else:
            await method()
        if i + 1 < repeat:
            await asyncio.sleep(delay)
    return f"Pressed {name}" + (f" ({action})" if action != "single" else "") + (f" x{repeat}" if repeat > 1 else "")


@tool()
async def press_sequence(buttons: list[str], delay: float = 0.35, device: Optional[str] = None) -> str:
    """Press several buttons in order, e.g. ["down", "down", "right", "select"]. Append ":double" or ":hold" to a button for that action."""
    if not buttons:
        raise ValueError("buttons is empty")
    if len(buttons) > 100:
        raise ValueError("at most 100 buttons per call")
    atv = await remote.connect(device)
    rc = atv.remote_control
    done = []
    for i, b in enumerate(buttons):
        bname, _, act_s = b.partition(":")
        name = normalize_button(bname)
        act = normalize_action(act_s or "single")
        method = getattr(rc, name)
        if name in ACTION_BUTTONS:
            await method(act)
        else:
            await method()
        done.append(b)
        if i + 1 < len(buttons):
            await asyncio.sleep(delay)
    return "Pressed " + ", ".join(done)


@tool()
async def swipe(
    direction: Optional[Literal["up", "down", "left", "right"]] = None,
    start_x: int = 500,
    start_y: int = 500,
    end_x: Optional[int] = None,
    end_y: Optional[int] = None,
    duration_ms: int = 300,
    device: Optional[str] = None,
) -> str:
    """Swipe on the remote's touch surface (coordinates 0-1000). Give a direction, or explicit start and end points."""
    if direction:
        d = {"up": (500, 800, 500, 200), "down": (500, 200, 500, 800), "left": (800, 500, 200, 500), "right": (200, 500, 800, 500)}[direction]
        start_x, start_y, end_x, end_y = d
    if end_x is None or end_y is None:
        raise ValueError("Give a direction, or end_x and end_y")
    atv = await remote.connect(device)
    await atv.touch.swipe(start_x, start_y, end_x, end_y, duration_ms)
    return f"Swiped from ({start_x},{start_y}) to ({end_x},{end_y})"


@tool()
async def touch_click(action: Literal["single", "double", "hold"] = "single", device: Optional[str] = None) -> str:
    """Click the remote's touch surface (same as pressing select on a clickpad remote)."""
    atv = await remote.connect(device)
    await atv.touch.click(normalize_action(action))
    return "Clicked"


# --------------------------------------------------------------------------- keyboard


@tool()
async def type_text(text: str, mode: Literal["replace", "append"] = "replace", device: Optional[str] = None) -> str:
    """Type into the focused text field on the Apple TV (search boxes, sign-in fields). Needs Companion pairing."""
    atv = await remote.connect(device)
    kb = atv.keyboard
    state = kb.text_focus_state
    if state == const.KeyboardFocusState.Unfocused:
        raise ToolError("No text field is focused on the Apple TV. Navigate to a text field first.")
    if mode == "append":
        await kb.text_append(text)
    else:
        await kb.text_set(text)
    current = await kb.text_get()
    return f"Text field now reads: {current!r}"


@tool()
async def read_text(device: Optional[str] = None) -> dict[str, Any]:
    """Read the focused text field and whether a keyboard is shown."""
    atv = await remote.connect(device)
    kb = atv.keyboard
    state = kb.text_focus_state
    text = await kb.text_get() if state == const.KeyboardFocusState.Focused else None
    return {"focus": state.name, "text": text}


@tool()
async def clear_text(device: Optional[str] = None) -> str:
    """Clear the focused text field."""
    atv = await remote.connect(device)
    await atv.keyboard.text_clear()
    return "Cleared"


# --------------------------------------------------------------------------- apps


@tool()
async def list_apps(device: Optional[str] = None) -> list[dict[str, str]]:
    """Installed apps with their bundle ids."""
    atv = await remote.connect(device)
    apps = await atv.apps.app_list()
    return sorted(({"name": a.name or "", "bundle_id": a.identifier} for a in apps), key=lambda a: a["name"].lower())


@tool()
async def open_app(app: str, device: Optional[str] = None) -> str:
    """Open an app by name ("YouTube"), bundle id ("com.google.ios.youtube") or deep link URL ("https://..." or "app-scheme://...")."""
    atv = await remote.connect(device)
    if "://" in app:
        await atv.apps.launch_app(app)
        return f"Opened {app}"
    apps = [(a.name or "", a.identifier) for a in await atv.apps.app_list()]
    found = match_app(apps, app)
    if found is None:
        raise ToolError(f"No installed app matches '{app}'. Use list_apps to see what is installed.")
    await atv.apps.launch_app(found[1])
    return f"Opened {found[0]} ({found[1]})"


@tool()
async def list_accounts(device: Optional[str] = None) -> list[dict[str, str]]:
    """User accounts on the Apple TV."""
    atv = await remote.connect(device)
    return [{"name": a.name or "", "id": a.identifier} for a in await atv.user_accounts.account_list()]


@tool()
async def switch_account(account: str, device: Optional[str] = None) -> str:
    """Switch to another user account by name or id."""
    atv = await remote.connect(device)
    accounts = await atv.user_accounts.account_list()
    q = account.lower()
    match = [a for a in accounts if a.identifier == account or (a.name or "").lower() == q]
    if not match:
        raise ToolError(f"No account '{account}'. Accounts: {', '.join(a.name or a.identifier for a in accounts)}")
    await atv.user_accounts.switch_account(match[0].identifier)
    return f"Switched to {match[0].name}"


# --------------------------------------------------------------------------- media, power, volume


@tool()
async def playback(
    action: Literal["play", "pause", "play_pause", "stop", "next", "previous", "seek", "skip_forward", "skip_backward", "shuffle", "repeat"],
    value: Optional[float] = None,
    mode: Optional[str] = None,
    device: Optional[str] = None,
) -> str:
    """Media control. seek: value = position in seconds. skip_forward/backward: value = seconds.
    shuffle: mode off|songs|albums. repeat: mode off|track|all."""
    atv = await remote.connect(device)
    rc = atv.remote_control
    if action == "seek":
        if value is None:
            raise ValueError("seek needs value (seconds)")
        await rc.set_position(int(value))
    elif action in ("skip_forward", "skip_backward"):
        await getattr(rc, action)(float(value or 0))
    elif action == "shuffle":
        states = {"off": const.ShuffleState.Off, "songs": const.ShuffleState.Songs, "albums": const.ShuffleState.Albums}
        await rc.set_shuffle(states[(mode or "off").lower()])
    elif action == "repeat":
        states = {"off": const.RepeatState.Off, "track": const.RepeatState.Track, "all": const.RepeatState.All}
        await rc.set_repeat(states[(mode or "off").lower()])
    else:
        await getattr(rc, action)()
    return f"Done: {action}"


@tool()
async def power(action: Literal["status", "on", "off"] = "status", device: Optional[str] = None) -> str:
    """Wake the Apple TV, put it to sleep, or read its power state."""
    atv = await remote.connect(device)
    if action == "on":
        await atv.power.turn_on(await_new_state=True)
    elif action == "off":
        await atv.power.turn_off(await_new_state=True)
    return f"Power: {atv.power.power_state.name}"


@tool()
async def volume(level: Optional[float] = None, step: Optional[Literal["up", "down"]] = None, device: Optional[str] = None) -> str:
    """Read the volume, set it (0-100), or step it up or down. Works when the Apple TV controls volume (HDMI-CEC or AirPlay speakers)."""
    atv = await remote.connect(device)
    if level is not None:
        await atv.audio.set_volume(max(0.0, min(100.0, float(level))))
    elif step == "up":
        await atv.audio.volume_up()
    elif step == "down":
        await atv.audio.volume_down()
    return f"Volume: {atv.audio.volume:.0f}"


# --------------------------------------------------------------------------- seeing the screen


async def _grab(device: Optional[str], backend: str) -> tuple[bytes, str]:
    backend = (backend or SCREENSHOT_BACKEND).lower()
    errors: list[str] = []
    order = {"auto": ["devtools", "quicktime"], "devtools": ["devtools"], "xcode": ["devtools"], "quicktime": ["quicktime"]}.get(backend)
    if order is None:
        raise ValueError("backend must be auto, devtools or quicktime")
    for b in order:
        try:
            if b == "devtools":
                return await devtools.screenshot(), "devtools"
            name = None
            if device:
                name = device
            return await quicktime.snapshot(name=name), "quicktime"
        except (DevToolsError, quicktime.QuickTimeError) as e:
            errors.append(f"{b}: {e}")
    raise ToolError("Could not take a screenshot. " + " | ".join(errors))


@tool(structured_output=False)
async def screenshot(
    max_width: int = 1280,
    format: Literal["jpeg", "png"] = "jpeg",
    save_to: Optional[str] = None,
    backend: Literal["auto", "devtools", "quicktime"] = "auto",
    device: Optional[str] = None,
) -> list[Any]:
    """See the Apple TV screen. Returns the image (scaled to max_width; 0 keeps full 4K size).

    save_to: optional file path to also save the full-resolution PNG.
    backend: devtools (Xcode route, needs developer pairing), quicktime (QuickTime route, needs the Apple TV
    paired in Xcode and Camera permission), or auto (try devtools, then quicktime).
    """
    png, used = await _grab(device, backend)
    if save_to:
        p = Path(save_to).expanduser()
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(png)
    data, fmt, size = images.prepare(png, max_width=max_width, fmt=format)
    note = f"{size[0]}x{size[1]} via {used}" + (f", saved to {save_to}" if save_to else "")
    return [Image(data=data, format=fmt), note]


@tool(structured_output=False)
async def watch_screen(
    frames: int = 3,
    interval: float = 1.0,
    max_width: int = 960,
    backend: Literal["auto", "devtools", "quicktime"] = "auto",
    device: Optional[str] = None,
) -> list[Any]:
    """A short live look: several screenshots `interval` seconds apart (for animations, loading, playback)."""
    if frames < 1 or frames > 10:
        raise ValueError("frames must be 1-10")
    out: list[Any] = []
    start = time.monotonic()
    for i in range(frames):
        png, used = await _grab(device, backend)
        data, fmt, _ = images.prepare(png, max_width=max_width)
        out.append(f"frame {i + 1} at +{time.monotonic() - start:.1f}s ({used})")
        out.append(Image(data=data, format=fmt))
        if i + 1 < frames:
            await asyncio.sleep(interval)
    return out


@tool()
async def record_screen(seconds: float = 10.0, path: Optional[str] = None, codec: Literal["hevc", "h264"] = "hevc") -> dict[str, Any]:
    """Record the Apple TV screen to an MP4 file on this Mac (developer route). Returns the file path."""
    if seconds <= 0 or seconds > 600:
        raise ValueError("seconds must be between 0 and 600")
    dest = Path(path).expanduser() if path else Path.home() / "Movies" / f"AppleTV {time.strftime('%Y-%m-%d %H.%M.%S')}.mp4"
    return await devtools.record(seconds, dest, codec=codec)


# --------------------------------------------------------------------------- developer setup


@tool()
async def developer_status() -> dict[str, Any]:
    """Screenshot setup: developer pairings, tunnel state, the device behind it, and QuickTime capture devices."""
    out = await devtools.status()
    try:
        out["quicktime_devices"] = await quicktime.list_devices(wait=3)
    except quicktime.QuickTimeError as e:
        out["quicktime_devices"] = {"unavailable": str(e)}
    return out


@tool()
async def developer_pair_start(name: Optional[str] = None) -> dict[str, Any]:
    """Pair this Mac with the Apple TV for developer services (screenshots, recording), like Xcode does.

    First ask the user to open Settings > Remotes and Devices > Remote App and Devices on the Apple TV.
    A PIN then appears on the TV; ask the user for it and call developer_pair_finish.
    """
    return await devtools.pair_start(name)


@tool()
async def developer_pair_finish(pin: str) -> dict[str, Any]:
    """Finish developer pairing with the PIN shown on the Apple TV."""
    return await devtools.pair_finish(pin)


@tool()
async def mount_developer_image() -> str:
    """Mount the Developer Disk Image on the Apple TV (needed for screenshots; downloads it the first time)."""
    return await devtools.mount_developer_image()


@tool()
async def reconnect(device: Optional[str] = None) -> str:
    """Drop and reopen connections (use after the Apple TV restarted or changed networks)."""
    await remote.close()
    try:
        await devtools.call("close", timeout=15)
    except DevToolsError:
        pass
    await remote.connect(device)
    return "Reconnected"


def run() -> None:
    mcp.run("stdio")
