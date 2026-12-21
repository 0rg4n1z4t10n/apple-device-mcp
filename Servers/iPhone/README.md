# iphone-mcp

An MCP server that lets an AI agent see and control your iPhone from your Mac: screenshots,
on-screen text with tap coordinates, taps, swipes, scrolling, typing, Home, App Switcher,
Spotlight, Control Center and opening apps.

It drives the phone in one of two ways and picks automatically (`--backend auto`, the default):

| Backend | What it needs | Notes |
|---|---|---|
| **WebDriverAgent** (`wda`) | Xcode, the phone paired with the Mac, Developer Mode on, and the WebDriverAgent runner installed and signed with your team | Sees and taps the real screen at full resolution, works while you use the phone, no Mac window involved. Reached through Xcode's own device tunnel, so no extra tools. |
| **iPhone Mirroring** (`mirroring`) | macOS 15+, iOS 18+, same Apple Account, phone locked and nearby. Not offered in the EU. | Nothing to install on the phone. Captures the iPhone Mirroring window and sends mouse and keyboard events to it, so it brings that window to the front while it works. |

`auto` uses WebDriverAgent when the runner is installed (it starts it through `devicectl` if
needed), and iPhone Mirroring otherwise.

## Install

1. Download `iphone-mcp-VERSION.pkg` from the latest
   [release](https://github.com/0rg4n1z4t10n/apple-device-mcp/releases) and open it. It installs
   `/usr/local/bin/iphone-mcp`. The package is unsigned; sign it with your own Developer ID if you
   prefer (`productsign --sign "Developer ID Installer: …" in.pkg out.pkg`), or right-click > Open.
2. Add it to Claude Code:

   ```sh
   claude mcp add iphone -- /usr/local/bin/iphone-mcp
   ```

   Options go after the binary, for example `claude mcp add iphone -- /usr/local/bin/iphone-mcp --backend mirroring`.
   For Claude Desktop, add to `claude_desktop_config.json`:

   ```json
   { "mcpServers": { "iphone": { "command": "/usr/local/bin/iphone-mcp" } } }
   ```

3. Grant macOS permissions to **the app that runs the server** (Terminal, iTerm, Claude, VS Code…),
   in System Settings > Privacy & Security, then restart that app:
   - **Screen & System Audio Recording**: needed for screenshots through iPhone Mirroring.
   - **Accessibility**: needed for taps, swipes and typing through iPhone Mirroring.

   WebDriverAgent needs neither. Check with `iphone-mcp doctor`, and show the system prompts
   with `iphone-mcp doctor --request` (run it from the same app that runs Claude Code).

## Setting up WebDriverAgent (optional, recommended)

1. Connect the iPhone by USB once, tap Trust, and turn on **Settings > Privacy & Security >
   Developer Mode**. Then turn on **Settings > Developer > Enable UI Automation**.
2. Open Xcode once so the phone is paired (Window > Devices and Simulators shows it).
3. Install a WebDriverAgent runner signed with your team. Each release includes
   `WebDriverAgentRunner-unsigned.zip` and `resign-wda.sh`, built from
   [appium/WebDriverAgent](https://github.com/appium/WebDriverAgent) (BSD-3-Clause):

   ```sh
   ./resign-wda.sh WebDriverAgentRunner-unsigned.zip "Apple Development: Your Name (TEAMID)" path/to/profile.mobileprovision
   xcrun devicectl device install app --device "Your iPhone" WebDriverAgentRunner-Runner.app
   ```

   A wildcard development provisioning profile that includes the phone works.
4. `iphone-mcp doctor` should now show `webdriveragent`. The runner is started automatically
   when the server needs it.

If you forward the port yourself (for example `iproxy 8100 8100`), pass `--wda-url http://127.0.0.1:8100`.

## Tools

| Tool | What it does |
|---|---|
| `iphone_status` | Backend, permissions, iPhone Mirroring window or WebDriverAgent connection, paired devices |
| `iphone_screenshot` | Screenshot (PNG or JPEG). Coordinates for other tools are pixels in the latest screenshot |
| `iphone_read_screen` | On-device OCR: every piece of text with tap coordinates |
| `iphone_tap`, `iphone_double_tap`, `iphone_long_press` | Touch at x, y |
| `iphone_tap_text` | Finds text with OCR and taps it |
| `iphone_swipe`, `iphone_scroll` | Drag gestures; `scroll down` shows content further down |
| `iphone_type_text`, `iphone_press_key` | Keyboard input into the focused field |
| `iphone_home`, `iphone_app_switcher`, `iphone_spotlight`, `iphone_control_center` | System navigation |
| `iphone_open_app` | By name (through Spotlight) or bundle id (through devicectl or WebDriverAgent) |
| `iphone_list_apps`, `iphone_list_devices` | Installed apps and paired devices (needs Xcode) |
| `iphone_wait` | Pause for the screen to settle |

## Options

| Flag | Environment variable | Default |
|---|---|---|
| `--backend auto\|mirroring\|wda` | `IPHONE_MCP_BACKEND` | `auto` |
| `--wda-url URL` | `IPHONE_MCP_WDA_URL` | found through Xcode's device tunnel |
| | `IPHONE_MCP_WDA_BUNDLE_ID` | any `*WebDriverAgentRunner*.xctrunner` |
| `--device NAME_OR_ID` | `IPHONE_MCP_DEVICE` | the only paired iPhone |
| `--scale N` | `IPHONE_MCP_SCALE` | `2` screenshot pixels per point |
| | `IPHONE_MCP_MAX_DIMENSION` | `1568` (0 = no limit) |
| | `IPHONE_MCP_DRAG_MODE` = `auto\|mouse\|wheel` | `auto`: iPhone Mirroring swipes vertically with trackpad scroll events, since macOS 26 ignores synthetic vertical drags |
| | `IPHONE_MCP_INVERT_SCROLL=1` | flip that scroll direction if swipes go the wrong way |
| | `IPHONE_MCP_RESTORE_CURSOR=0` | leave the Mac pointer where the last gesture ended |

## Limits

- iPhone Mirroring pauses when the phone is unlocked or in use, can't show Face ID prompts, and
  content with DRM captures black.
- Through iPhone Mirroring the server brings its window to the front for each action, and the
  Mac pointer moves briefly (it's put back afterwards).
- Pinch and rotate gestures aren't available.

## Development

```sh
cd Servers/iPhone
swift test
swift run iphone-mcp doctor
scripts/build-pkg.sh 0.0.1 /tmp/dist
python3 scripts/smoke_test.py /tmp/…/iphone-mcp
```

CI (`.github/workflows/iphone-mcp.yml`) runs the tests, builds the universal PKG, installs it and
runs the smoke test on GitHub's macOS runners. Releases call the same workflow.
