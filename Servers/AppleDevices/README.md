# iphone-mcp

An MCP server that lets an AI agent see and control your iPhone natively from your Mac:
screenshots, taps, swipes, typing, hardware buttons, opening and quitting apps, and (with
WebDriverAgent) the on-screen element tree and system alerts.

It talks to the phone the way Xcode does, through Apple's developer services, and never drives a
Mac window. It picks a route per phone on first use (`--backend auto`, the default):

| Route | How it works | Needs |
|---|---|---|
| **CoreDevice** (`coredevice`), iOS 27 | The same developer services Xcode 27's Device Hub uses: touch, button and keyboard events go to the phone's own HID daemon over CoreDevice's connection; screenshots come from `devicectl device capture screenshot`; apps launch through `devicectl`. Nothing is installed on the phone. iOS only accepts touches and typing while the Mac holds a Device Hub picture stream, so the server opens one with the first touch and closes it after 2 minutes without input; while it's open the phone shows that the Mac is controlling it and blocks its camera and microphone apps. | Xcode 27 on the Mac; on the phone, iOS 27, Developer Mode and the Xcode 27 Developer Disk Image (Xcode mounts it when the phone connects); phone unlocked |
| **WebDriverAgent** (`wda`) | Apple's XCTest UI automation, through a small runner app on the phone ([WebDriverAgent](https://github.com/appium/WebDriverAgent), BSD-3-Clause). Adds the element tree with labels, tap by label and alerts. | Developer Mode, Settings > Developer > Enable UI Automation, and the runner signed with your team |

With both available, touches go through CoreDevice and the element tree and alerts come from
WebDriverAgent. Without WebDriverAgent, `iphone_read_screen` and `iphone_tap_text` read the screen
with on-device OCR instead.

iOS 26 and earlier mostly refuse CoreDevice remote control (some iOS 26 phones accept it with
Xcode 27's disk image, so the server tries), and those phones use WebDriverAgent for input.
For the picture, any iPhone on a USB cable can also be seen the way QuickTime's movie recording
does (CoreMediaIO screen capture, iOS 8 and later, no Developer Mode); the server uses it when the
other routes can't show the screen. macOS asks for Camera permission for the app that runs the
server the first time.

## Install

1. Download `iphone-mcp-VERSION.pkg` from the latest
   [release](https://github.com/0rg4n1z4t10n/apple-device-mcp/releases) and open it. It installs
   `/usr/local/bin/iphone-mcp`. The package is unsigned; sign it with your own Developer ID if you
   prefer (`productsign --sign "Developer ID Installer: …" in.pkg out.pkg`), or right-click > Open.
2. Prepare the iPhone (once): connect it by USB, tap Trust, turn on **Settings > Privacy & Security >
   Developer Mode**, and open Xcode 27 once so it pairs and mounts the Developer Disk Image
   (Xcode's Device Hub should show the phone). That is all the CoreDevice route needs.
3. Optional, for the element tree and alerts, or for iOS 26 and earlier: install WebDriverAgent.
   Turn on **Settings > Developer > Enable UI Automation**, then sign and install the runner from
   the same release:

   ```sh
   ./resign-wda.sh WebDriverAgentRunner-unsigned.zip "Apple Development: Your Name (TEAMID)" path/to/profile.mobileprovision
   xcrun devicectl device install app --device "Your iPhone" WebDriverAgentRunner-Runner.app
   ```

   A wildcard development provisioning profile that includes the phone works. For a profile with
   an explicit app id, pass that bundle id as a fourth argument and set `IPHONE_MCP_WDA_BUNDLE_ID`.
   The server starts the runner itself when it needs it.
4. Add the server to Claude Code:

   ```sh
   claude mcp add iphone -- /usr/local/bin/iphone-mcp
   ```

   For Claude Desktop, add to `claude_desktop_config.json`:

   ```json
   { "mcpServers": { "iphone": { "command": "/usr/local/bin/iphone-mcp" } } }
   ```

5. Check everything with `iphone-mcp doctor`. `iphone-mcp self-check` (or the `iphone_self_check`
   tool) tries every route with the phone on the cable, including whether USB capture and the
   iOS 27 developer connection work at the same time over one cable. It sends no touches.

## Tools

| Tool | What it does |
|---|---|
| `iphone_status` | Which route is in use, the device, and why the other route isn't |
| `iphone_screenshot` | Screenshot of the phone. Coordinates for other tools are pixels in the latest screenshot |
| `iphone_ui_tree` | On-screen elements (buttons, cells, fields, text) with labels, ids, values and tap coordinates (WebDriverAgent) |
| `iphone_tap_element` | Taps the element with a given label, accessibility id or value (WebDriverAgent) |
| `iphone_tap`, `iphone_double_tap`, `iphone_long_press` | Touch at x, y |
| `iphone_swipe`, `iphone_scroll` | Drag gestures; `scroll down` shows content further down |
| `iphone_type_text`, `iphone_press_key` | Typing into the focused field |
| `iphone_read_screen`, `iphone_tap_text` | On-device OCR of the screenshot, for content without accessibility labels |
| `iphone_wait_for` | Waits for text to appear or disappear, or for the screen to change or settle |
| `iphone_alert` | Reads, accepts or dismisses system alerts, by button name (WebDriverAgent) |
| `iphone_home`, `iphone_app_switcher`, `iphone_spotlight`, `iphone_control_center` | System navigation |
| `iphone_press_button`, `iphone_lock` | Home and volume buttons; lock and wake (on CoreDevice the side button toggles) |
| `iphone_open_app`, `iphone_close_app`, `iphone_active_app` | Apps by name or bundle id; which app is in front |
| `iphone_open_url` | Opens a web link or an app's deep link on the phone (Xcode 27) |
| `iphone_clipboard` | Reads or sets the phone's clipboard text (Xcode 27) |
| `iphone_list_apps`, `iphone_list_devices` | Installed apps and paired devices (Xcode's devicectl) |
| `iphone_setup` | Reports which routes the phone offers, and on request pairs it, mounts Xcode's disk image, shows the Developer Mode switch, or turns AssistiveTouch on or off over USB (experimental) |
| `iphone_self_check` | Tries every route, including USB capture and the developer connection together |
| `iphone_wait` | Pause |

Every tool that changes the screen accepts `screenshot_after: true` to return the new screen in
the same call.

## Options

| Flag | Environment variable | Default |
|---|---|---|
| `--backend auto\|coredevice\|wda` | `IPHONE_MCP_BACKEND` | `auto` |
| `--device NAME_OR_ID` | `IPHONE_MCP_DEVICE` | the only paired iPhone |
| `--wda-url URL` | `IPHONE_MCP_WDA_URL` | found through Xcode's device tunnel (also tries 127.0.0.1:8100) |
| | `IPHONE_MCP_WDA_BUNDLE_ID` | any `*WebDriverAgentRunner*.xctrunner` on the phone |
| `--scale N` | `IPHONE_MCP_SCALE` | `2` screenshot pixels per point |
| | `IPHONE_MCP_MAX_DIMENSION` | `1568` (0 = no limit) |

## Limits

- UI control needs the phone unlocked; `iphone_lock` can wake it, but a passcode has to be
  entered on the phone.
- On CoreDevice, typing uses a US keyboard layout; other characters go through the phone's
  clipboard and Command-V. The frontmost app isn't reported.
- The CoreDevice input service and picture stream are private Apple API from Xcode 27 and may
  change with Xcode updates. `iphone-mcp doctor` shows whether it works on your Mac and phone.
- Experimental, to be proven on a real phone: `iphone_setup` reads Developer Mode and changes
  AssistiveTouch through macOS's MobileDevice framework (no Developer Mode needed), and checks
  whether the phone offers testmanagerd's remote automation service, a possible input route for
  iOS 17 to 26 with nothing installed. Input through that service isn't built yet.
- While the picture stream is open, iOS blocks apps that use the camera or microphone, and a
  phone call or FaceTime ends it. Ending remote control on the phone unpairs the Mac.
- Pinch and rotate gestures aren't exposed yet. Apps with DRM content capture black.

## Development

```sh
cd Servers/iPhone
swift test
scripts/build-pkg.sh 0.0.1 /tmp/dist
python3 scripts/smoke_test.py .build/release/iphone-mcp
python3 scripts/e2e_simulator.py .build/release/iphone-mcp http://127.0.0.1:8100   # WebDriverAgent running in a simulator
```

CI (`.github/workflows/iphone-mcp.yml`) runs the tests, builds the universal PKG and the unsigned
WebDriverAgent runner, installs the PKG, drives an iOS Simulator end to end through the server and
WebDriverAgent, and on a macOS 27 / Xcode 27 runner checks that the CoreDevice plumbing loads and
that CoreDeviceService answers and AVConference makes a screen-sharing offer
(`iphone-mcp probe-coredevice`). Releases call the same workflow.

The CoreDevice wire format, the picture-stream start sequence (AVConference offer, mode 5) and the
tunnel keep-alive come from [ipb](https://github.com/ipbtools/ipb) (MIT); the touch-needs-a-stream
finding and message shapes are documented by pymobiledevice3. The implementation here is independent.
