# iphone-mcp

An MCP server that lets an AI agent see and control your iPhone natively from your Mac:
screenshots, the on-screen element tree with labels, taps, swipes, typing, hardware buttons,
system alerts, and opening and quitting apps.

It works the way Xcode's UI tests do. A small XCTest runner on the phone
([WebDriverAgent](https://github.com/appium/WebDriverAgent), BSD-3-Clause) uses XCTest's event
synthesis (private APIs that Xcode itself uses) to send real touches and key presses to the phone
and to read its accessibility tree. The server reaches the runner over Xcode's own CoreDevice
tunnel and starts it with `devicectl`, so there is nothing else to install and no Mac window is
involved. It also works while you're using the phone.

## Install

1. Download `iphone-mcp-VERSION.pkg` from the latest
   [release](https://github.com/0rg4n1z4t10n/apple-device-mcp/releases) and open it. It installs
   `/usr/local/bin/iphone-mcp`. The package is unsigned; sign it with your own Developer ID if you
   prefer (`productsign --sign "Developer ID Installer: …" in.pkg out.pkg`), or right-click > Open.
2. Prepare the iPhone (once):
   - Connect it by USB, tap Trust, open Xcode once so it pairs (Window > Devices and Simulators).
   - Turn on **Settings > Privacy & Security > Developer Mode**, then **Settings > Developer >
     Enable UI Automation**.
3. Sign and install the runner from the same release:

   ```sh
   ./resign-wda.sh WebDriverAgentRunner-unsigned.zip "Apple Development: Your Name (TEAMID)" path/to/profile.mobileprovision
   xcrun devicectl device install app --device "Your iPhone" WebDriverAgentRunner-Runner.app
   ```

   A wildcard development provisioning profile that includes the phone works. For a profile with
   an explicit app id, pass that bundle id as a fourth argument and set `IPHONE_MCP_WDA_BUNDLE_ID`.
4. Add the server to Claude Code:

   ```sh
   claude mcp add iphone -- /usr/local/bin/iphone-mcp
   ```

   For Claude Desktop, add to `claude_desktop_config.json`:

   ```json
   { "mcpServers": { "iphone": { "command": "/usr/local/bin/iphone-mcp" } } }
   ```

5. Check everything with `iphone-mcp doctor`. No macOS privacy permissions are needed.

## Tools

| Tool | What it does |
|---|---|
| `iphone_status` | WebDriverAgent connection, iOS version, paired devices |
| `iphone_screenshot` | Screenshot of the phone. Coordinates for other tools are pixels in the latest screenshot |
| `iphone_ui_tree` | On-screen elements (buttons, cells, fields, text) with labels, ids, values and tap coordinates |
| `iphone_tap_element` | Taps the element with a given label, accessibility id or value |
| `iphone_tap`, `iphone_double_tap`, `iphone_long_press` | Touch at x, y |
| `iphone_swipe`, `iphone_scroll` | Drag gestures; `scroll down` shows content further down |
| `iphone_type_text`, `iphone_press_key` | Typing into the focused field |
| `iphone_read_screen`, `iphone_tap_text` | On-device OCR of the screenshot, for content without accessibility labels |
| `iphone_wait_for` | Waits for text to appear or disappear, or for the screen to change or settle |
| `iphone_alert` | Reads, accepts or dismisses system alerts, by button name |
| `iphone_home`, `iphone_app_switcher`, `iphone_spotlight`, `iphone_control_center` | System navigation |
| `iphone_press_button`, `iphone_lock` | Home and volume buttons; lock and wake |
| `iphone_open_app`, `iphone_close_app`, `iphone_active_app` | Apps by name or bundle id; which app is in front |
| `iphone_list_apps`, `iphone_list_devices` | Installed apps and paired devices (Xcode's devicectl) |
| `iphone_wait` | Pause |

Every tool that changes the screen accepts `screenshot_after: true` to return the new screen in
the same call.

## Options

| Flag | Environment variable | Default |
|---|---|---|
| `--device NAME_OR_ID` | `IPHONE_MCP_DEVICE` | the only paired iPhone |
| `--wda-url URL` | `IPHONE_MCP_WDA_URL` | found through Xcode's device tunnel (also tries 127.0.0.1:8100) |
| | `IPHONE_MCP_WDA_BUNDLE_ID` | any `*WebDriverAgentRunner*.xctrunner` on the phone |
| `--scale N` | `IPHONE_MCP_SCALE` | `2` screenshot pixels per point |
| | `IPHONE_MCP_MAX_DIMENSION` | `1568` (0 = no limit) |

## Limits

- The phone must be unlocked for UI control; `iphone_lock locked:false` wakes it, but a passcode
  has to be entered on the phone.
- Pinch and rotate gestures aren't exposed yet.
- Apps with DRM content capture black in screenshots.

## Development

```sh
cd Servers/iPhone
swift test
scripts/build-pkg.sh 0.0.1 /tmp/dist
python3 scripts/smoke_test.py .build/release/iphone-mcp
python3 scripts/e2e_simulator.py .build/release/iphone-mcp http://127.0.0.1:8100   # WebDriverAgent running in a simulator
```

CI (`.github/workflows/iphone-mcp.yml`) runs the tests, builds the universal PKG and the unsigned
WebDriverAgent runner, installs the PKG, and drives an iOS Simulator end to end through the server
and WebDriverAgent on GitHub's macOS runners. Releases call the same workflow.
