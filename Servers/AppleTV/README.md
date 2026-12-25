# Apple TV helper

This is the Apple TV part of [apple-device-mcp](../AppleDevices/README.md): the package installs it
in `/usr/local/lib/apple-device-mcp/appletv`, and the one server offers its tools as `appletv_*`
(and falls back to it for Apple TV screenshots, buttons, typing and apps). It can still run on its
own as an MCP server, as described below; releases no longer ship its separate package.

Lets an AI agent (Claude Code, Claude Desktop, any MCP client) control and see an Apple TV
from a Mac on the same network.

- **Control, like the Siri Remote and the iOS Remote app:** every remote button (single, double,
  hold), touch swipes, typing into text fields, opening apps by name or deep link, switching user
  accounts, media keys, seek, power and volume. Uses [pyatv](https://github.com/postlund/pyatv)
  over the Companion and AirPlay protocols.
- **Seeing, natively:** screenshots and a live look (a burst of frames) at the Apple TV screen, with
  no screen scraping of other apps. Two routes, both talking to macOS or the Apple TV directly:
  - *QuickTime route* (works with nothing set up): the Mac receives the Apple TV as a video device,
    exactly like QuickTime Player's New Movie Recording. The bundled `atv-capture` helper keeps the
    capture open, so frames come back in a fraction of a second. No Xcode, nothing on the TV.
  - *Device Hub route* (main route on tvOS 27 once set up): the developer services Xcode's Device
    Hub uses, over a no-root RemoteXPC tunnel via
    [pymobiledevice3](https://github.com/doronz88/pymobiledevice3), with no Xcode needed: screen
    capture, a live picture stream (`watch_screen`), Siri Remote buttons as HID events, MP4
    recording. Older tvOS keeps screenshots from this route where available and falls back to the
    QuickTime route and the Remote app protocol.
- **State:** now playing (title, app, position, artwork), foreground app, power, volume,
  keyboard focus and the text in it.

## Install

1. Download `appletv-mcp-<version>-arm64.pkg` from the
   [latest release](https://github.com/0rg4n1z4t10n/apple-device-mcp/releases/latest) and open it.
   It is unsigned: if macOS blocks it, open System Settings > Privacy & Security and choose
   **Open Anyway**. It installs to `/usr/local/lib/appletv-mcp` with a command at
   `/usr/local/bin/appletv-mcp`. Apple Silicon Macs, macOS 13 or later.
2. Add it to Claude Code:

   ```sh
   claude mcp add appletv -- /usr/local/bin/appletv-mcp
   ```

   With more than one Apple TV, pick one: `claude mcp add appletv -e APPLETV_MCP_DEVICE="Living Room" -- /usr/local/bin/appletv-mcp`.

   For Claude Desktop, add to `claude_desktop_config.json`:

   ```json
   { "mcpServers": { "appletv": { "command": "/usr/local/bin/appletv-mcp" } } }
   ```

3. The first time the server looks for devices, macOS asks whether the app running it (for example
   Terminal) may find devices on your local network. Allow it.
4. The first screenshot opens the Apple TV as a video device: macOS asks for **Camera** access for the
   app running the server, and the TV may ask you to allow this Mac. Allow both.

## First-time pairing

Ask the agent to set things up; it walks through these with you. Each step shows a PIN on the TV.

| What | Tools | On the Apple TV |
|---|---|---|
| Buttons, apps, typing, power | `pair_start` with `companion`, then `pair_finish` | nothing to open; the PIN appears |
| Now playing, artwork, media keys | `pair_start` with `airplay`, then `pair_finish` | the PIN appears |
| Device Hub route (tvOS 27 main route) | `developer_pair_start`, then `developer_pair_finish`; then `developer_mode` and `developer_probe` | open Settings > Remotes and Devices > Remote App and Devices first |

Pairings are saved in the server's own folder, `~/Library/Application Support/apple-device-mcp/appletv`
(`pyatv.conf` and `pymobiledevice3/`), never in `~/.pyatv.conf` or `~/.pymobiledevice3`, and reused.
`APPLE_DEVICE_MCP_DATA` moves the folder.

Screenshots need no pairing: they use the QuickTime route. If QuickTime Player > File > New Movie
Recording can show your Apple TV (pick it in the menu next to the record button), the server can too.

The optional Xcode route mounts Apple's Developer Disk Image on the Apple TV the first time (downloaded
once), just as Xcode does. If the Apple TV is already paired with this Mac in Xcode, you can skip
developer pairing: start the server with `APPLETV_MCP_TUNNEL=native`.

After developer pairing, ask the agent to run `developer_probe`. It reports which of Device Hub's
services (screen capture, live stream, HID input, display info, remote automation) your Apple TV
offers and which answer, mounting the Developer Disk Image first if needed. `developer_probe` with
`try_button` presses Menu once through HID to confirm the button route. If Developer Mode is off,
`developer_mode` can show its switch in Settings or turn it on (the Apple TV restarts).

## Tools

| Tool | What it does |
|---|---|
| `discover` | Find Apple TVs and show which protocols are paired |
| `pair_start`, `pair_finish` | Pair a protocol with the PIN shown on the TV |
| `status` | Power, foreground app, now playing, volume, keyboard focus, available features |
| `press` | One button, with `single`, `double` or `hold`, optionally repeated (`route: xcode` sends it as Device Hub does) |
| `hid_button` | Xcode route: any HID usage page and code |
| `press_sequence` | Several buttons in order, e.g. `["down","down","select"]`, `"right:hold"` |
| `swipe`, `touch_click` | Touch-surface gestures |
| `type_text`, `read_text`, `clear_text` | Text fields (search, sign-in) |
| `list_apps`, `open_app` | Installed apps; open by name, bundle id or URL |
| `list_accounts`, `switch_account` | tvOS user profiles |
| `now_playing` | Metadata and optional artwork |
| `playback` | play, pause, stop, next, previous, seek, skip, shuffle, repeat |
| `power`, `volume` | Wake, sleep, volume |
| `screenshot` | The screen as an image (scaled; `max_width: 0` for full size; `save_to` for the PNG) |
| `watch_screen` | Live look: frames for a few seconds at a set rate |
| `capture_status`, `stop_capture` | The QuickTime-route video device and capture state |
| `record_screen` | Xcode route: MP4 recording saved on the Mac |
| `developer_status`, `developer_pair_start`, `developer_pair_finish`, `mount_developer_image` | Xcode route setup |
| `developer_probe` | Which Device Hub services the Apple TV offers and which answer |
| `developer_mode` | Read Developer Mode, show its switch, or turn it on |
| `remote_automation_probe` | Experimental: testmanagerd's remote automation service (tvOS 17-26 input lead) |
| `reconnect` | Drop and reopen connections |

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `APPLETV_MCP_DEVICE` | only device found | Name, identifier or IP of the Apple TV to use |
| `APPLETV_MCP_HOSTS` | scan with Bonjour | Comma-separated IPs to scan when Bonjour is blocked |
| `APPLETV_MCP_STORAGE` | `~/Library/Application Support/apple-device-mcp/appletv/pyatv.conf` | Where pyatv keeps pairing credentials |
| `APPLETV_MCP_SCREENSHOT` | `auto` | `auto` (Xcode route when set up, else QuickTime), `quicktime` or `xcode` |
| `APPLETV_MCP_CONTROL` | `auto` | `auto` (Device Hub HID on tvOS 27 when set up, else the Remote app protocol), `remote` or `xcode` |
| `APPLETV_MCP_CAPTURE_NAME` | first Apple TV | Part of the video device's name, when several are offered |
| `APPLETV_MCP_CAPTURE_IDLE` | `120` | Seconds without a screenshot before the capture closes |
| `APPLETV_MCP_TUNNEL` | `auto` | `userspace` (own pairing), `native` (Xcode pairing) or `auto` |
| `APPLETV_MCP_DEV_UDID` | only pairing | Which developer pairing to use when there are several |
| `APPLETV_MCP_AUTO_MOUNT` | `1` | Mount the Developer Disk Image automatically when needed |

## Command line

```sh
appletv-mcp            # run the MCP server on stdio (what MCP clients do)
appletv-mcp scan       # list Apple TVs on the network
appletv-mcp doctor     # check screenshot setup and capture devices
appletv-mcp --version
```

## Limits

- Protected video (most streaming apps) shows black in screenshots and recordings. The UI is fine.
- The Device Hub route's HID button codes follow the HID standard and still need a check on a real
  Apple TV (`developer_probe` with `try_button`). If a Device Hub press fails, the server uses the
  Remote app protocol instead; set `APPLETV_MCP_CONTROL=remote` to always use it.
- Device Hub's live picture and input services ship in the tvOS 27 Developer Disk Image; tvOS 26 and
  earlier don't have them.
- tvOS has no accessibility tree over these routes; the agent reads the screen from screenshots.
- Volume only works when the Apple TV controls the volume (HDMI-CEC or AirPlay speakers).

## Development

```sh
cd Servers/AppleTV
uv venv && uv pip install -e ".[test]"
uv run --no-sync pytest
packaging/build_pkg.sh   # macOS: builds the .pkg into build/out
```

## License

Apache-2.0, see [LICENSE](../../LICENSE). The built `atv-devtools` helper includes pymobiledevice3
and is distributed under GPL-3.0-or-later; [NOTICE.md](NOTICE.md) has the details.
