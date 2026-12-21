# Research: seeing and controlling Apple TV and iPhone from a Mac

As of 21 December 2026. Full write-up, with sources: [Apple TV and iPhone control from a Mac: research](https://claude.ai/artifact/12WvytvzJ3CNPdFViNVjz8) (Claude Doc).

## Recommended route for each job

| Job | Primary | Fallback |
| --- | --- | --- |
| Apple TV control | [pyatv](https://github.com/postlund/pyatv) (Companion + AirPlay/MRP) over the LAN, PIN pairing, MIT. Carry a patched copy: tvOS 26.5+ needs the `TVRCSessionStart` handshake for power and app launch, and URL playback fails on tvOS 26.2 to 27.x (PR #2846). Pin `srptools<2`. | Appium/WebDriverAgent on tvOS, to read the focused element; long term a Swift Companion stack like [itsytv-core](https://github.com/nickustinov/itsytv-macos) |
| Apple TV picture | Wireless capture through AVFoundation, the path QuickTime's "New Movie Recording > Apple TV" uses: set `kCMIOHardwarePropertyAllowScreenCaptureDevices`, open the Apple TV as an `AVCaptureDevice`. Prior art: [tvcap](https://github.com/matthewlyle/tvcap) (MIT). | pymobiledevice3 `developer dvt screenshot` over the developer tunnel (GPL, separate process); HDMI capture card |
| iPhone control | [WebDriverAgent](https://github.com/appium/WebDriverAgent) (BSD-3) on the phone, launched with `xcrun devicectl device process launch`, driven over HTTP. CI builds it unsigned; it is signed with the user's team. | iPhone Mirroring window + CGEvent input + ScreenCaptureKit/Vision OCR ([mirroir-mcp](https://github.com/jfarcand/iphone-mirroir-mcp), Apache-2.0) |
| iPhone picture | USB capture through AVFoundation (same CoreMediaIO flag; trusted iPhone appears as a capture device). Prior art: [TetherShot](https://github.com/apoorvdarshan/TetherShot) (MIT). | WebDriverAgent MJPEG; pymobiledevice3 DVT screenshots over Wi-Fi; iPhone Mirroring window |

No route needs SIP changes. Developer Mode and signing are needed only for WebDriverAgent and the developer-tunnel routes.

## Licenses

- Bundle or port: pyatv (MIT), itsytv-macos (MIT), tvcap (MIT), TetherShot (MIT), go-ios (MIT), WebDriverAgent (BSD-3-Clause), Appium (Apache-2.0), mirroir-mcp (Apache-2.0).
- Separate helper process only: pymobiledevice3 (GPL-3.0), UxPlay (GPL-3.0).
- Avoid: mobilecli and DeviceKit-iOS (FSL-1.1, not open source).

## CI on GitHub's public macOS runners

Can test: builds, the MCP layer, pyatv against its fake Apple TV on 127.0.0.1 (from pyatv's source tree, unicast config), iOS and tvOS simulators (XCUITest, WebDriverAgent, `simctl io` screenshots), signing, notarization, DMG/PKG and releases. Pin simulator runtimes (iOS 26.5 sims can fail to boot with Xcode 26.6).

Can't test: real devices, Bonjour discovery (blocked by Local Network privacy), permissions for a separately launched signed app.

Release secrets: Developer ID Application + Installer .p12 (base64) and password, a keychain password, App Store Connect API key (.p8, key ID, issuer ID), team ID.

## Open questions for real hardware

- Apple TV capture from a non-QuickTime app on macOS 26/27, and its lag.
- USB iPhone capture speed; developer-tunnel screenshot frame rate.
- Developer-tunnel screenshots on tvOS 27.
- Whether Apple TV HDMI carries HDCP on menus.
- iPhone Mirroring availability in the user's region (not offered in the EU).
