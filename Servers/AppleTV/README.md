# Apple TV MCP server

Lets an AI agent (Claude Code, Claude Desktop, any MCP client) control and see an Apple TV
from a Mac on the same network.

- **Control, like the Siri Remote and the iOS Remote app:** every remote button (single, double,
  hold), touch swipes, typing into text fields, opening apps by name or deep link, switching user
  accounts, media keys, seek, power and volume. Uses [pyatv](https://github.com/postlund/pyatv)
  over the Companion and AirPlay protocols.
- **Seeing, like Xcode and QuickTime:** screenshots in full 4K, a short series of frames, and MP4
  screen recordings. Two routes:
  - *Xcode route* (`devtools`, default): Apple's developer screen-capture service over a no-root
    RemoteXPC tunnel, via [pymobiledevice3](https://github.com/doronz88/pymobiledevice3).
  - *QuickTime route* (`quicktime`): the bundled `atv-capture` helper reads a frame the way
    QuickTime's New Movie Recording does.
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

## First-time pairing

Ask the agent to set things up; it walks through these with you. Each step shows a PIN on the TV.

| What | Tools | On the Apple TV |
|---|---|---|
| Buttons, apps, typing, power | `pair_start` with `companion`, then `pair_finish` | nothing to open; the PIN appears |
| Now playing, artwork, media keys | `pair_start` with `airplay`, then `pair_finish` | the PIN appears |
| Screenshots and recording | `developer_pair_start`, then `developer_pair_finish` | open Settings > Remotes and Devices > Remote App and Devices first |

Pairings are saved (`~/.pyatv.conf` and `~/.pymobiledevice3/`) and reused. The first screenshot
also mounts Apple's Developer Disk Image on the Apple TV (downloaded once), just as Xcode does.

If the Apple TV is already paired with this Mac in Xcode (Window > Devices and Simulators), you can
skip developer pairing: start the server with `APPLETV_MCP_TUNNEL=native`.

For the QuickTime route, check that QuickTime Player > File > New Movie Recording can show the
Apple TV, then allow Camera access for the app running the server when macOS asks.

## Tools

| Tool | What it does |
|---|---|
| `discover` | Find Apple TVs and show which protocols are paired |
| `pair_start`, `pair_finish` | Pair a protocol with the PIN shown on the TV |
| `status` | Power, foreground app, now playing, volume, keyboard focus, available features |
| `press` | One button, with `single`, `double` or `hold`, optionally repeated |
| `press_sequence` | Several buttons in order, e.g. `["down","down","select"]`, `"right:hold"` |
| `swipe`, `touch_click` | Touch-surface gestures |
| `type_text`, `read_text`, `clear_text` | Text fields (search, sign-in) |
| `list_apps`, `open_app` | Installed apps; open by name, bundle id or URL |
| `list_accounts`, `switch_account` | tvOS user profiles |
| `now_playing` | Metadata and optional artwork |
| `playback` | play, pause, stop, next, previous, seek, skip, shuffle, repeat |
| `power`, `volume` | Wake, sleep, volume |
| `screenshot` | The screen as an image (scaled; `max_width: 0` for full 4K; `save_to` for the PNG) |
| `watch_screen` | Several frames a set interval apart |
| `record_screen` | MP4 recording saved on the Mac |
| `developer_status`, `developer_pair_start`, `developer_pair_finish`, `mount_developer_image` | Screenshot setup |
| `reconnect` | Drop and reopen connections |

## Settings

| Variable | Default | Meaning |
|---|---|---|
| `APPLETV_MCP_DEVICE` | only device found | Name, identifier or IP of the Apple TV to use |
| `APPLETV_MCP_HOSTS` | scan with Bonjour | Comma-separated IPs to scan when Bonjour is blocked |
| `APPLETV_MCP_STORAGE` | `~/.pyatv.conf` | Where pyatv keeps pairing credentials |
| `APPLETV_MCP_SCREENSHOT` | `auto` | `auto`, `devtools` or `quicktime` |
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
- tvOS has no accessibility tree over these routes; the agent reads the screen from screenshots.
- Volume only works when the Apple TV controls the volume (HDMI-CEC or AirPlay speakers).

## Development

```sh
cd Servers/AppleTV
python3 -m venv .venv && . .venv/bin/activate
pip install -e ".[test]"
pytest
packaging/build_pkg.sh   # macOS: builds the .pkg into build/out
```
