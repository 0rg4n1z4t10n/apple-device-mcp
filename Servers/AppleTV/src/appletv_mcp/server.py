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
    RemoteError,
    RemoteManager,
    device_summary,
    match_app,
    normalize_action,
    normalize_button,
    playing_summary,
    send_button,
)

log = logging.getLogger(__name__)

INSTRUCTIONS = """\
Controls an Apple TV on the local network with the same protocol as the iOS Remote app, and sees
its screen the same way QuickTime Player's New Movie Recording does (the Mac receives the Apple TV
as a video device). Nothing is installed on the Apple TV and Xcode is not needed.

Typical loop: screenshot -> press/press_sequence/type_text/open_app -> screenshot again.
Use watch_screen for a short live look (animations, loading, playback).
First use: discover, then pair_start + pair_finish for "companion" (buttons, apps, typing, power)
and "airplay" (now playing). Each pairing shows a PIN on the TV that the user reads out.
The first screenshot may make macOS ask for Camera access and the TV ask to allow this Mac.
Navigation on tvOS is focus-based: move with up/down/left/right, activate with select, go back with menu.
"""

remote = RemoteManager()
devtools = DevTools()
live = quicktime.LiveCapture()
mcp = MCPServer(name="appletv", version=__version__, instructions=INSTRUCTIONS)

SCREENSHOT_BACKEND = os.environ.get("APPLETV_MCP_SCREENSHOT", "auto").lower()
CONTROL_ROUTE = os.environ.get("APPLETV_MCP_CONTROL", "auto").lower()
DEVICE_HUB_MIN_OS = 27  # tvOS 27's Developer Disk Image carries Device Hub's input and display services

# Siri Remote buttons as HID usages (page, code) for the Xcode route (CoreDevice remote HID,
# what Device Hub uses). Consumer-page Menu usages are standard HID; home is the AC Home usage.
# These still need confirming on a real Apple TV: developer_probe(try_button=True) presses Menu once.
HID_BUTTONS: dict[str, tuple[int, int]] = {
    "up": (0x0C, 0x42),
    "down": (0x0C, 0x43),
    "left": (0x0C, 0x44),
    "right": (0x0C, 0x45),
    "select": (0x0C, 0x41),
    "menu": (0x0C, 0x40),
    "home": (0x0C, 0x223),
    "play_pause": (0x0C, 0xCD),
    "volume_up": (0x0C, 0xE9),
    "volume_down": (0x0C, 0xEA),
}
BACKENDS = {
    "quicktime": ["quicktime"],
    "xcode": ["devtools"],
    "devtools": ["devtools"],
}


from pyatv import exceptions as pyatv_exceptions  # noqa: E402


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
            except pyatv_exceptions.NotSupportedError as e:
                # pyatv says "<feature> is not supported" when no protocol that offers it is
                # paired, which reads as if the Apple TV can't do it at all.
                raise ToolError(
                    f"The Apple TV didn't accept this over the Remote protocol ({e}). Usually that means this Mac isn't paired "
                    "with it for that protocol yet: run pair_start with protocol companion, type the PIN the TV shows into "
                    "pair_finish, then try again (discover shows which protocols have credentials)."
                ) from e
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
    try:
        data = playing_summary(await atv.metadata.playing())
    except pyatv_exceptions.NotSupportedError as e:
        data = {"state": "unknown", "unavailable": f"The Apple TV gave no now-playing details ({e}); nothing may be playing."}
    try:
        app = atv.metadata.app
    except pyatv_exceptions.NotSupportedError:
        app = None
    data["app"] = {"name": app.name, "bundle_id": app.identifier} if app else None
    result: list[Any] = [data]
    if include_artwork and "unavailable" not in data:
        try:
            art = await atv.metadata.artwork(width=512)
        except pyatv_exceptions.NotSupportedError:
            art = None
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
    route: Optional[Literal["auto", "remote", "xcode"]] = None,
    device: Optional[str] = None,
) -> str:
    """Press a Siri Remote button.

    Buttons: up, down, left, right, select, menu (back), home (TV button), top_menu, play_pause, play, pause,
    stop, next, previous, skip_forward, skip_backward, volume_up, volume_down, channel_up, channel_down,
    guide, control_center, screensaver, sleep (power off), wake (power on). `action` applies to the d-pad, select,
    menu and home (hold select = context menu).
    route: "auto" (default) sends the button through Device Hub's HID service on a developer-paired tvOS 27
    Apple TV, as Xcode does, and through the iOS Remote app's protocol otherwise or if that fails.
    "remote" or "xcode" force one route (xcode: d-pad, select, menu, home, play_pause and volume only).
    """
    name = normalize_button(button)
    act = normalize_action(action)
    if repeat < 1 or repeat > 50:
        raise ValueError("repeat must be between 1 and 50")
    chosen = (route or CONTROL_ROUTE).lower()
    if chosen == "auto":
        # A Remote-protocol pairing is the route the user set up for this TV: use it first. Device
        # Hub's HID service (which only ever reaches an Apple TV) when the TV isn't paired that way.
        if await _remote_paired(device):
            chosen = "remote"
        else:
            chosen = "xcode" if name in HID_BUTTONS and await _device_hub_ready() else "remote"
        if chosen == "xcode":
            try:
                return await _press_hid(name, action, repeat, delay)
            except DevToolsError as e:
                log.warning("Device Hub button failed (%s); using the Remote protocol", e)
                chosen = "remote"
    if chosen == "xcode":
        if name not in HID_BUTTONS:
            raise ValueError(f"{name} has no HID mapping; use route remote")
        return await _press_hid(name, action, repeat, delay)
    atv = await remote.connect(device)
    for i in range(repeat):
        await send_button(atv, name, act)
        if i + 1 < repeat:
            await asyncio.sleep(delay)
    return f"Pressed {name}" + (f" ({action})" if action != "single" else "") + (f" x{repeat}" if repeat > 1 else "")


async def _press_hid(name: str, action: str, repeat: int, delay: float) -> str:
    page, code = HID_BUTTONS[name]
    hold = 1.0 if action == "hold" else 0.05
    for i in range(repeat):
        await devtools.button(page, code, hold)
        if action == "double":
            await asyncio.sleep(0.08)
            await devtools.button(page, code, hold)
        if i + 1 < repeat:
            await asyncio.sleep(delay)
    return f"Pressed {name} via Device Hub" + (f" ({action})" if action != "single" else "") + (f" x{repeat}" if repeat > 1 else "")


async def _remote_paired(device: Optional[str]) -> bool:
    """Whether this Mac holds Companion (or MRP) credentials for the Apple TV."""
    try:
        conf = await remote.resolve(device)
    except Exception:  # noqa: BLE001
        return False
    return any(s.credentials for s in conf.services if s.protocol.name.lower() in ("companion", "mrp"))


@tool()
async def press_sequence(buttons: list[str], delay: float = 0.35, device: Optional[str] = None) -> str:
    """Press several buttons in order, e.g. ["down", "down", "right", "select"]. Append ":double" or ":hold" to a button for that action."""
    if not buttons:
        raise ValueError("buttons is empty")
    if len(buttons) > 100:
        raise ValueError("at most 100 buttons per call")
    atv = await remote.connect(device)
    steps = []
    for b in buttons:
        bname, _, act_s = b.partition(":")
        steps.append((b, normalize_button(bname), normalize_action(act_s or "single")))
    done = []
    for i, (b, name, act) in enumerate(steps):
        await send_button(atv, name, act)
        done.append(b)
        if i + 1 < len(buttons):
            await asyncio.sleep(delay)
    return "Pressed " + ", ".join(done)


@tool()
async def hid_button(usage_page: int, usage_code: int, hold: float = 0.05) -> str:
    """Xcode route: send any HID button (usage page and code, e.g. 0x0C/0x40) through Apple's developer HID service."""
    return await devtools.button(usage_page, usage_code, hold)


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


# --------------------------------------------------------------------------- playing media on the TV

_playing: dict[str, asyncio.Task] = {}


def _pyatv_can_play_url() -> bool:
    """Whether pyatv carries the AirPlay 2 remote-control queue that tvOS 26.2 and later need."""
    try:
        from pyatv.protocols.raop.protocols import airplayv2

        return hasattr(airplayv2.AirPlayV2, "setup_url_stream")
    except Exception:  # noqa: BLE001
        return False


@tool()
async def play_media(source: str, position: float = 0.0, device: Optional[str] = None) -> str:
    """Play a video or audio file on the Apple TV over AirPlay: an http(s) URL the TV can reach, or a
    file on this Mac (served to the TV from here). Returns once playback has started; it keeps
    playing until it ends or stop_media. Needs the TV paired for AirPlay (pair_start with protocol
    airplay). Protected (DRM) video shows black.
    """
    if not _pyatv_can_play_url():
        raise ToolError("This build's AirPlay player lacks the fix tvOS 26.2 and later need for playing URLs.")
    path = os.path.expanduser(source)
    if not source.lower().startswith(("http://", "https://")):
        if not os.path.isfile(path):
            raise ValueError(f"{source} is neither an http(s) URL nor a file on this Mac.")
        source = path
    atv = await remote.connect(device)
    key = device or "default"
    old = _playing.pop(key, None)
    if old and not old.done():
        old.cancel()
    task = asyncio.create_task(atv.stream.play_url(source, position=max(0.0, position)))
    _playing[key] = task
    # play_url only returns when the media ends: wait a little for an early failure, then report.
    done, _ = await asyncio.wait({task}, timeout=8)
    if done:
        exc = task.exception()
        if exc is not None:
            if "auth" in str(exc).lower() or isinstance(exc, pyatv_exceptions.AuthenticationError):
                raise ToolError(f"The Apple TV turned AirPlay down ({exc}). Pair it for AirPlay with pair_start (protocol airplay) and pair_finish.")
            raise ToolError(f"The Apple TV didn't play {source}: {type(exc).__name__}: {exc}")
        return f"Played {source} to the end."
    return f"Playing {source} on the Apple TV" + (f" from {position:.0f} s" if position else "") + ". Use stop_media to stop it."


@tool()
async def stream_audio(source: str, device: Optional[str] = None) -> str:
    """Stream an audio file to a HomePod, HomePod mini, Apple TV or other AirPlay speaker: a file on
    this Mac or an http(s) URL, sent from here over AirPlay audio (RAOP). Returns once it has
    started; it plays until it ends or stop_media. Pass the speaker's name as device (discover
    lists them)."""
    path = os.path.expanduser(source)
    if not source.lower().startswith(("http://", "https://")):
        if not os.path.isfile(path):
            raise ValueError(f"{source} is neither an http(s) URL nor a file on this Mac.")
        source = path
    atv = await remote.connect(device)
    key = device or "default"
    old = _playing.pop(key, None)
    if old and not old.done():
        old.cancel()
    task = asyncio.create_task(atv.stream.stream_file(source))
    _playing[key] = task
    done, _ = await asyncio.wait({task}, timeout=8)
    if done:
        exc = task.exception()
        if exc is not None:
            if "auth" in str(exc).lower() or isinstance(exc, pyatv_exceptions.AuthenticationError):
                raise ToolError(f"The speaker turned AirPlay down ({exc}). Pair it with pair_start (protocol raop or airplay) and pair_finish.")
            raise ToolError(f"The speaker didn't play {source}: {type(exc).__name__}: {exc}")
        return f"Played {source} to the end."
    return f"Streaming {source}. Use stop_media to stop it."


@tool()
async def stop_media(device: Optional[str] = None) -> str:
    """Stop what play_media or stream_audio started."""
    key = device or "default"
    task = _playing.pop(key, None)
    stopped = False
    if task and not task.done():
        task.cancel()
        stopped = True
    try:
        atv = await remote.connect(device)
        await atv.remote_control.stop()
        stopped = True
    except Exception as e:  # noqa: BLE001
        if not stopped:
            raise ToolError(f"Nothing was stopped: {e}") from e
    return "Stopped playback."


# --------------------------------------------------------------------------- seeing the screen


async def _device_hub_ready() -> bool:
    """True when this Mac has developer access to a tvOS 27+ Apple TV (Device Hub services)."""
    if not await devtools.has_setup():
        return False
    major = await devtools.os_major()
    return major is not None and major >= DEVICE_HUB_MIN_OS


async def _grab(device: Optional[str], backend: Optional[str], live_ok: bool = False) -> tuple[bytes, str]:
    choice = (backend or SCREENSHOT_BACKEND).lower()
    if choice == "auto":
        # Device Hub services first where the Apple TV has them (tvOS 27+), like Xcode;
        # otherwise, and as a fallback, the QuickTime capture.
        order = ["devtools", "quicktime"] if await devtools.has_setup() else ["quicktime"]
    else:
        order = BACKENDS.get(choice)
    if order is None:
        raise ValueError("backend must be auto, quicktime or xcode")
    errors: list[str] = []
    for b in order:
        try:
            if b == "devtools":
                if live_ok and await _device_hub_ready():
                    try:
                        return await devtools.live_frame(), "Device Hub live picture"
                    except DevToolsError as e:
                        errors.append(f"live: {e}")
                return await devtools.screenshot(), "Device Hub screenshot"
            png, _info = await live.frame(name=device or None)
            return png, "QuickTime route"
        except (DevToolsError, quicktime.QuickTimeError) as e:
            errors.append(f"{'xcode' if b == 'devtools' else b}: {e}")
    raise ToolError("Could not see the Apple TV screen. " + " | ".join(errors))


@tool(structured_output=False)
async def screenshot(
    max_width: int = 1280,
    format: Literal["jpeg", "png"] = "jpeg",
    save_to: Optional[str] = None,
    backend: Optional[Literal["quicktime", "xcode", "auto"]] = None,
    device: Optional[str] = None,
) -> list[Any]:
    """See the Apple TV screen now. Returns the image (scaled to max_width; 0 keeps full size).

    With developer pairing it uses Device Hub's screen capture service, as Xcode does; otherwise the QuickTime
    route, where the Mac receives the Apple TV as a video device (QuickTime Player > New Movie Recording).
    save_to: optional file path to also save the full-resolution PNG.
    backend: leave unset for auto; "xcode" or "quicktime" to force one route.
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
    seconds: float = 3.0,
    fps: float = 2.0,
    max_width: int = 960,
    backend: Optional[Literal["quicktime", "xcode", "auto"]] = None,
    device: Optional[str] = None,
) -> list[Any]:
    """Live look at the Apple TV: frames from the running capture for `seconds` at `fps` (at most 20 frames).

    Use it to follow animations, loading screens, scrolling or playback after pressing a button.
    On tvOS 27 with developer pairing the frames come from Device Hub's live picture stream.
    """
    frames = max(1, min(20, int(round(seconds * fps)) or 1))
    interval = 1.0 / fps if fps > 0 else 1.0
    out: list[Any] = []
    start = time.monotonic()
    for i in range(frames):
        t0 = time.monotonic()
        png, used = await _grab(device, backend, live_ok=True)
        data, fmt, _ = images.prepare(png, max_width=max_width)
        out.append(f"frame {i + 1}/{frames} at +{time.monotonic() - start:.1f}s ({used})")
        out.append(Image(data=data, format=fmt))
        if i + 1 < frames:
            await asyncio.sleep(max(0.0, interval - (time.monotonic() - t0)))
    return out


@tool()
async def capture_status() -> dict[str, Any]:
    """The QuickTime-route picture: video devices macOS offers, and whether the capture is running."""
    out: dict[str, Any] = {"running": live.running, "current": live.info or None}
    try:
        out["devices"] = await quicktime.list_devices(wait=4)
    except quicktime.QuickTimeError as e:
        out["devices"] = {"unavailable": str(e)}
    if not out.get("devices"):
        out["hint"] = (
            "No Apple TV video device yet. Check that QuickTime Player > File > New Movie Recording lists the "
            "Apple TV under the record button's arrow menu, with the Apple TV awake and on the same network."
        )
    return out


@tool()
async def stop_capture() -> str:
    """Stop receiving the Apple TV picture (QuickTime capture and Device Hub live stream)."""
    await live.close()
    await devtools.live_stop()
    return "Capture stopped"


@tool()
async def record_screen(seconds: float = 10.0, path: Optional[str] = None, codec: Literal["hevc", "h264"] = "hevc") -> dict[str, Any]:
    """Optional Xcode route: record the screen to an MP4 on this Mac. Needs developer pairing (developer_pair_start)."""
    if seconds <= 0 or seconds > 600:
        raise ValueError("seconds must be between 0 and 600")
    dest = Path(path).expanduser() if path else Path.home() / "Movies" / f"AppleTV {time.strftime('%Y-%m-%d %H.%M.%S')}.mp4"
    return await devtools.record(seconds, dest, codec=codec)


# --------------------------------------------------------------------------- developer setup


@tool()
async def developer_status() -> dict[str, Any]:
    """Optional Xcode route: developer pairings and tunnel state. Not needed for screenshots."""
    return await devtools.status()


@tool()
async def developer_pair_start(name: Optional[str] = None) -> dict[str, Any]:
    """Optional Xcode route: pair this Mac with the Apple TV for developer services (recording, backup screenshots).
    Not needed for normal use.

    First ask the user to open Settings > Remotes and Devices > Remote App and Devices on the Apple TV.
    A PIN then appears on the TV; ask the user for it and call developer_pair_finish.
    """
    return await devtools.pair_start(name)


@tool()
async def developer_pair_finish(pin: str) -> dict[str, Any]:
    """Finish developer pairing with the PIN shown on the Apple TV."""
    return await devtools.pair_finish(pin)


@tool()
async def developer_probe(try_screenshot: bool = True, try_button: bool = False) -> dict[str, Any]:
    """Optional Xcode route: check which of Xcode Device Hub's services this Apple TV offers and which answer.

    Opens the developer tunnel (pair first with developer_pair_start/finish, or use an Xcode pairing),
    lists the developer services, mounts the Developer Disk Image if they are missing, and tries display
    info, live-stream support, a screenshot and (only with try_button) one Menu press through HID.
    """
    return await devtools.probe(try_screenshot=try_screenshot, try_button=try_button)


@tool()
async def developer_mode(action: Literal["status", "reveal", "enable"] = "status") -> dict[str, Any]:
    """Developer Mode on the developer-paired Apple TV: read it, show its switch in Settings, or turn it on.

    "enable" restarts the Apple TV, so ask the user first. Needed for Device Hub's services.
    """
    return await devtools.developer_mode(action)


@tool()
async def remote_automation_probe() -> dict[str, Any]:
    """Experimental: check testmanagerd's remote automation service (tvOS 17-26 input lead). Sends no input."""
    return await devtools.remote_automation_probe()


@tool()
async def mount_developer_image() -> str:
    """Optional Xcode route: mount Apple's Developer Disk Image on the Apple TV (only for record_screen / backend xcode)."""
    return await devtools.mount_developer_image()


@tool()
async def reconnect(device: Optional[str] = None) -> str:
    """Drop and reopen connections (use after the Apple TV restarted or changed networks)."""
    await remote.close()
    await live.close()
    try:
        await devtools.call("close", timeout=15)
    except DevToolsError:
        pass
    await remote.connect(device)
    return "Reconnected"


def run() -> None:
    mcp.run("stdio")
