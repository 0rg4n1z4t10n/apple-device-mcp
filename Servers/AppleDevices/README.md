# apple-device-mcp

One MCP server that lets an AI agent see and control every Apple device paired with your Mac:
iPhone, iPad, Apple TV, Apple Watch, Vision Pro, HomeView, and an iPhone's CarPlay screen. It pairs
with many devices at once; every tool takes `device` (a name or identifier from `list_devices`), and
with one device it can be left out.

It talks to devices the way Xcode does, through Apple's developer services, and never drives a
Mac window. Each call goes to the best route for that device's platform and falls back to the next:

| Route | What it gives | Devices | Needs |
|---|---|---|---|
| **Device Hub / CoreDevice** (Xcode 27) | Touch, buttons, keyboard, Siri Remote; screenshots; apps, links, clipboard; and every other CoreDevice action and feature through the generic tools | Any device Xcode pairs with: iPhone, iPad, Apple TV, Apple Watch, Vision Pro, HomeView | Xcode 27 on the Mac; on the device, OS 27, Developer Mode and Xcode 27's disk image |
| **WebDriverAgent** (XCTest runner app) | Element tree with labels, tap by label, alerts; touches on iOS 26 and earlier | iPhone, iPad; Apple TV for the element tree | The runner signed with your team (attached to each release) |
| **QuickTime-style capture** (CoreMediaIO) | Live picture with no Developer Mode | Any screen macOS offers, as QuickTime's New Movie Recording does: iPhone and iPad on USB, Apple TV on the network | Camera permission for the app running the server |
| **Remote protocol** (the Remote app's, through pyatv) | Siri Remote buttons, text entry, apps, playback, power, volume, accounts | Apple TV (also HomePod and other AirPlay devices pyatv supports) | Pairing with `appletv_pair_start` and a PIN |

Booted **simulators** (iPhone, iPad, Apple TV, Apple Watch, Vision Pro) show up as devices too:
screenshots, recordings, apps, links and the clipboard go through `simctl`, and touches, Siri Remote
buttons and the element tree through WebDriverAgent running in the simulator (port 8100, or
`--wda-url`).

The Remote protocol, the Apple TV's own developer tunnel and its wireless capture come from the
Apple TV helper, a self-contained program inside the package, offered as `appletv_*` tools.

## Install

1. Download `apple-device-mcp-VERSION.pkg` from the latest
   [release](https://github.com/0rg4n1z4t10n/apple-device-mcp/releases) and open it. It installs
   `/usr/local/bin/apple-device-mcp`, the Apple TV helper in `/usr/local/lib/apple-device-mcp`, and
   `/usr/local/bin/apple-device-tunnel`, which reaches these devices from elsewhere (see
   [Tunnel](../../Tunnel/README.md); its Linux builds are on the release too).
   The package is unsigned; sign it with your Developer ID if you prefer
   (`productsign --sign "Developer ID Installer: …" in.pkg out.pkg`), or right-click > Open.
2. Add it to Claude Code (and remove the older separate servers if you had them):

   ```sh
   claude mcp add apple-devices -- /usr/local/bin/apple-device-mcp
   claude mcp remove iphone; claude mcp remove appletv
   ```

3. Prepare each device once:
   - **iPhone, iPad:** connect by USB, tap Trust, turn on Settings > Privacy & Security > Developer
     Mode, and open Xcode 27 once so it pairs and mounts the disk image.
   - **Apple TV, Apple Watch, Vision Pro, HomeView:** pair in Xcode 27 (Window > Devices and
     Simulators, or Device Hub) and turn on Developer Mode, or use `pair_device`. An Apple TV can also
     be paired without Xcode with `appletv_developer_pair_start` / `appletv_developer_pair_finish`,
     and for the Remote protocol with `appletv_pair_start` / `appletv_pair_finish`.
   - `developer_disk_image` with `mount: true` mounts Xcode's disk image when a device rebooted.
4. Optional WebDriverAgent (element tree and alerts; touches on iOS 26 and earlier): turn on
   Settings > Developer > Enable UI Automation, then sign and install the runner from the release:

   ```sh
   ./resign-wda.sh WebDriverAgentRunner-unsigned.zip "Apple Development: Your Name (TEAMID)" profile.mobileprovision
   xcrun devicectl device install app --device "Your iPhone" WebDriverAgentRunner-Runner.app
   ```

   The Apple TV runner is `WebDriverAgentRunner-tvOS-unsigned.zip`, signed the same way.
5. Check with `apple-device-mcp doctor` (lists devices and routes). `apple-device-mcp self-check
   --device "Your iPhone"` tries every iPhone route, including USB capture and the developer
   connection together over one cable.

## Tools

| Tool | Devices | What it does |
|---|---|---|
| `list_devices` | all | Paired devices with platform, OS, connection and feature count; QuickTime capture screens |
| `device_details` | all | devicectl's report (details, lockState, displays, ddiServices, apps, processes, files, ...) and the CoreDevice features the device offers |
| `screenshot` | all | Device Hub capture, else QuickTime-style capture, else the Apple TV helper. Touch coordinates are pixels in the latest screenshot |
| `read_screen`, `wait_for` | all | On-device OCR of the screen; wait for text or a change |
| `tap`, `double_tap`, `long_press`, `swipe`, `scroll`, `tap_text`, `press_key`, `app_switcher`, `spotlight`, `control_center`, `lock` | iPhone, iPad, HomeView | Touch and navigation |
| `ui_tree`, `tap_element`, `alert` | iPhone, iPad (tree and alerts on Apple TV too) | XCTest elements (WebDriverAgent) |
| `type_text` | all with a keyboard | Device Hub keyboard; Remote protocol on Apple TV |
| `press_button`, `home` | all | Hardware buttons; Siri Remote buttons on Apple TV |
| `remote` | Apple TV | Siri Remote sequences: Device Hub HID on tvOS 27, Remote protocol otherwise |
| `hid_button` | all | Any HID usage page and code through Device Hub |
| `open_app`, `close_app`, `list_apps`, `active_app`, `open_url`, `clipboard` | all | Apps, links, clipboard through devicectl (Remote protocol for Apple TV apps) |
| `carplay` | iPhone in a car | CarPlay display: list displays, screenshot, open links on it |
| `quicktime_capture` | any screen | List capture screens, snapshot one, stop |
| `devicectl`, `devicectl_help` | all | Any devicectl command (processes, install, files, orientation, simulate location, appearance, profiles, sysdiagnose, rename, ...) |
| `coredevice_action`, `coredevice_feature` | all | Any CoreDevice action, or any feature service on the device, as JSON mapped to XPC: everything Device Hub reaches |
| `developer_disk_image`, `pair_device`, `phone_setup`, `self_check`, `control_status` | all / iPhone | Setup and diagnosis |
| `remote_mac` | another Mac | Its own Screen Sharing, signed in with that Mac's account (`apple-device-mcp mac-login HOST` keeps it in the Keychain): screenshot, click, double/right click, drag, scroll, type, key chords, clipboard. Never the legacy VNC password. The remote Mac should run macOS 26.6.1, 27.2 or later |
| `appletv_*` | Apple TV | The helper: discover, pair, press, swipe, type, apps, playback, power, volume, now playing, screenshots, live picture, recording, developer pairing, Developer Mode, remote automation probe |

Tools that change the screen accept `screenshot_after: true`.

## State and options

The server and the Apple TV helper keep their state (Remote protocol pairings, the helper's
developer pairing records) in `~/Library/Application Support/apple-device-mcp`, never in
`~/.pyatv.conf` or `~/.pymobiledevice3`. Set `APPLE_DEVICE_MCP_DATA` to move it.

Device work runs in a worker process that the server restarts if it crashes, so one failing call
returns an error instead of closing the connection. Every call is logged to `logs/server.log` in
that folder; a crash also leaves an `apple-device-mcp-*.ips` report in
`~/Library/Logs/DiagnosticReports`. Set `APPLE_DEVICE_MCP_SUPERVISE=off` to run without the worker.

With several devices paired, tools that are not given a `device` act only when there is no doubt
(one real device). The `remote` and `appletv_*` tools only ever act on an Apple TV, and screen
capture never opens a camera (Continuity Camera devices are skipped).

| Flag | Environment variable | Default |
|---|---|---|
| `--device NAME_OR_ID` | `APPLE_DEVICE_MCP_DEVICE` | the only paired device |
| `--backend auto\|coredevice\|wda` | `APPLE_DEVICE_MCP_BACKEND` | `auto` (iPhone/iPad touch route) |
| `--wda-url URL` | `APPLE_DEVICE_MCP_WDA_URL` | found through Xcode's device tunnel |
| | `APPLE_DEVICE_MCP_WDA_BUNDLE_ID` | any `*WebDriverAgentRunner*.xctrunner` |
| `--scale N` | `APPLE_DEVICE_MCP_SCALE` | `2` screenshot pixels per point |
| `--no-appletv-helper` | `APPLE_DEVICE_MCP_APPLETV_HELPER=off` | helper on |
| | `APPLE_DEVICE_MCP_ALLOWED_DEVICES` | every device; a comma-separated list of names, identifiers or UDIDs limits the server to those (for a tunnel client allowed only some devices) |
| | `APPLETV_MCP_*` | the helper's own settings (see Servers/AppleTV/README.md) |

## What is tested, and what only a real device can prove

CI on GitHub's macOS runners, for every release:

- **iPhone and iPad simulators**, end to end through the server and WebDriverAgent: devices found,
  screenshots, element tree, opening Settings and General, scrolling, OCR, typing into search,
  quitting apps, links, clipboard, recordings, Home button, alerts.
- **Apple TV simulator** with WebDriverAgent's tvOS runner: Siri Remote d-pad, select, hold, menu,
  TV button, element tree, apps, OCR, recordings.
- **Apple Watch and Vision Pro simulators**: screenshots, apps, OCR, clipboard and links on Vision
  Pro, recordings, and clean refusals for input they can't take.
- **A stand-in Device Hub** (a fake `devicectl` with an iPhone, iPad, Apple TV, Watch, Vision Pro,
  HomeView and a CarPlay display): every real-device route, the exact devicectl commands sent, and
  that Device Hub input without a device fails with a reason instead of hanging.
- The Apple TV helper against pyatv's fake Apple TV (Remote protocol), the CoreDevice plumbing on a
  macOS 27 / Xcode 27 runner, unit tests, and the installed package.

Only real hardware can prove: Device Hub input (touches, keys, Siri Remote and Watch buttons),
which features each OS actually offers, the picture stream iOS needs for touches, CarPlay display
ids, HomeView's platform name, and QuickTime-style capture (CI has no devices to capture).
The runners' simulators run OS 26.5; Device Hub itself needs OS 27.

- iPhone touches on iOS 27 need the Device Hub picture stream held open; the phone shows that the
  Mac is controlling it and blocks camera and microphone apps meanwhile.
- iOS 26 and earlier mostly refuse Device Hub input; WebDriverAgent covers them.
- The CoreDevice services are private Apple API from Xcode 27 and may change with Xcode updates.

## Development

```sh
cd Servers/AppleDevices
swift test
scripts/build-pkg.sh 0.0.1 /tmp/dist path/to/appletv-mcp-0.0.1-macos-arm64.tar.gz
python3 scripts/smoke_test.py .build/release/apple-device-mcp
python3 scripts/e2e_fake_devicehub.py .build/release/apple-device-mcp      # stand-in Device Hub
python3 scripts/boot_simulator.py Watch && python3 scripts/e2e_fleet_simulators.py .build/release/apple-device-mcp
```

CI: `.github/workflows/apple-device-mcp.yml` (calls `appletv-mcp.yml` for the helper, whose Python
tooling runs through uv). Releases run it when VERSION changes on master.

The CoreDevice wire format, the picture-stream start sequence and the tunnel keep-alive come from
[ipb](https://github.com/ipbtools/ipb) (MIT); message shapes are documented by pymobiledevice3.
The implementation here is independent.

## License

Apache-2.0, see [LICENSE](../../LICENSE) and [NOTICE.md](../../NOTICE.md). The package installs
both in `/usr/local/share/doc/apple-device-mcp`, with the notices of the tunnel's Go libraries.
