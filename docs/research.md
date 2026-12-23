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

## Update: native routes (21 December 2026)

Computer-use routes (driving the iPhone Mirroring window) are out. Private Apple APIs and device-level events are fine.

| Job | Native primary | Fallback |
| --- | --- | --- |
| iPhone control | CoreDevice remote input, the path Xcode 27's Device Hub uses (`remote.hid.*`, `remote.universalhid`). iOS 27, Developer Mode, Xcode 27 developer disk image; nothing installed on the phone. References: pymobiledevice3 `developer core-device hid` (GPL), [ipb](https://github.com/ipbtools/ipb) (MIT) | WebDriverAgent for iOS 26 and earlier |
| iPhone picture | CoreDevice `viewdevicescreen` live HEVC stream, decoded with VideoToolbox; stills with `xcrun devicectl device capture screenshot` (Xcode 27) | CoreMediaIO USB capture |
| Apple TV control | Companion and MRP (the Remote app's protocol) through pyatv | CoreDevice remote input on tvOS 27, untested on real hardware |
| Apple TV picture | CoreMediaIO wireless capture (QuickTime's path) | `devicectl` or developer-services screenshots |

- Xcode's MCP (`xcrun mcpbridge`, headless `xcrun mcp-server` in Xcode 27) builds, runs and debugs on devices, but its screen and input tools work only with simulators.
- iPhone Mirroring and Apple's own Apple TV remote stack on the Mac (TVRemoteCore, rapportd) need Apple-only entitlements, confirmed by reading their signatures on GitHub's runners with `.github/workflows/research-inspect.yml`.

## Update: older iOS and ranking by preference (21 December 2026)

Preference order: native with nothing on the device, then an app on the device, then a jailbreak tweak.

| iOS | Picture | Input |
| --- | --- | --- |
| 27 and later | CoreDevice live stream (or QuickTime USB capture) | CoreDevice remote input, nothing installed |
| 26 and earlier | QuickTime USB capture through AVFoundation (iOS 8+, about 59 fps; status bar frozen at 9:41 and notifications hidden while capturing) | WebDriverAgent (app on the phone). Nothing-installed alternatives are an external USB/Bluetooth HID device with AssistiveTouch, or the weak accessibility-audit service |

- Raw USB capture reimplementations (quicktime_video_hack) stop working on macOS 26, which requires an Apple entitlement; use AVFoundation.
- FaceTime remote control, Apple Support screen sharing, Classroom, MDM, Universal Control and Sidecar can't serve as input from a Mac.
- On-device app option for iOS 26+: [TouchSynthesis](https://github.com/willfaust/TouchSynthesis). Jailbreak tweaks (ZXTouch, TrollVNC) exist only for older iOS and chips; none for iOS 27.
- Apple TV is unchanged: Companion/MRP for control, QuickTime wireless capture for the picture.

## Update: devicectl map and reverse-engineering findings (21 December 2026)

- Every `devicectl` command is one CoreDevice request to a daemon on the developer disk image; the full map (command, service, feature) is in the research doc. The [research-devicectl workflow](../.github/workflows/research-devicectl.yml) dumps the help text, feature lists and disk-image daemons on Xcode 26.6 and 27.1.
- **Apple TV on tvOS 27:** Xcode 27's tvOS disk image carries `dtuhidd` (with a `remote.hid.tvremote` Siri Remote feature), `dtremotedisplayd` (live stream) and `dtscreencaptured`. Native live picture and input on Apple TV are likely; untested on hardware.
- **iPhone on iOS 27:** an audio-only media stream is enough to make the phone accept touches.
- **Older iOS:** possible input through Xcode 27's disk image on iOS 26 (one report); testmanagerd's `remote.automation` session (iOS and tvOS 17+) may inject events without a runner app (untested); AssistiveTouch can be switched on over USB (`pymobiledevice3 lockdown assistive-touch on`) for a USB/Bluetooth HID gadget.
- **New in Xcode 27 devicectl:** `process openURL`, `pasteboard`, `profile install` (configuration profiles without MDM), `settings`, `simulate`, `capture`.

## Update: cameras, microphones and devices as outputs (22 December 2026)

| Job | Route | Notes |
| --- | --- | --- |
| iPhone camera and Desk View | Continuity Camera via AVFoundation (`.continuityCamera`, `.deskViewCamera`, photo up to 12 MP) | iPhone only; phone must be locked; Info.plist needs `NSCameraUseContinuityCameraDeviceType`; conflicts with Device Hub, so switch between them |
| iPhone microphone | Continuity Camera audio device | Mic-only untested |
| Apple TV video or image | pyatv `play_url` with PR #2846 (commit 8848ad3) remote-control queue; answer the tvOS 27 event-channel request | Stock pyatv 0.18 fails on tvOS 26.2+ |
| Apple TV audio | pyatv `stream_file` | Reported broken on tvOS 27; probe first |
| Apple TV app or link | pyatv `launch_app(url)` or `devicectl device process openURL` | |
| Mac sound to Apple TV | User picks the route once, then play into it (as airlift does) | Code-only route picking needs Apple entitlements |
| Mac screen to Apple TV | Only a live HLS cast (3-7 s lag); real AirPlay mirroring needs FairPlay (unmerged lcd1232/pyatv PR 1) | |
| iPad as display | Sidecar via private `SidecarCore` (`SidecarDisplayManager`), as SidecarLauncher does; works on macOS 26 and 27 | iPad must be unlocked; recover by killing SidecarRelay through CoreDevice |

Not possible: iPad as a Mac webcam, AirPlay to an iPad, AirDrop to a chosen device without a person.

## Update: remote Macs and other Apple devices (23 December 2026)

**Remote Mac, nothing installed:** speak Apple's RFB 3.889 to the remote Mac's own Screen Sharing server (`screensharingd`, TCP 5900) with the Mac account (security type 33 RSA/SRP, fallback 30). Apple's extensions give its own codec, clipboard, display selection and curtain mode. High Performance mode (HEVC 4:4:4 over SRTP, UDP 5900 to 5902) is documented by open-source reimplementations (AGPL, reference only). The remote Mac needs Screen Sharing or Remote Management with control turned on once in System Settings, and must have the fixes for CVE-2026-65400 (26.6.1) and CVE-2026-112473 (27.2). Suggested base: the [RoyalVNCKit fork](https://github.com/v-fil/royalvnc) (Swift, MIT). Device Hub doesn't target Macs.

| Device | Route |
| --- | --- |
| Apple Watch, watchOS 27 | Device Hub CoreDevice path: live screen, touch, Digital Crown, side and Action buttons; network pairing without the iPhone |
| Apple Watch, older | Through the iPhone's Apple Watch Mirroring, captured and tapped on the iPhone |
| Vision Pro | `devicectl` management; picture through AirPlay Mirror My View or QuickTime over the Developer Strap; no native input |
| HomePod and HomePod mini | pyatv: now playing, playback, volume, audio streaming |
| HomeView | AirPlay receiver; likely the Apple TV path (tvOS 27.2 fork), needs a pyatv probe |
| CarPlay | Device Hub's CarPlay Simulator for a USB iPhone only |
| AirPods, AirTag | Private Bluetooth calls for AirPods modes; FindMy.py for locations after an Apple account sign-in |

**macOS 27 and visionOS 27 disk images (checked 23 December 2026 on an Xcode 27.1 runner):**

- macOS 27: only Siri evaluation tools, no screen or input service, so Device Hub can't drive a Mac.
- visionOS 27: the same device services as iOS 27, except that input is a pointer, keyboard, buttons and scroll with no touch. It has a live stream, screenshots and recording of the main display, clipboard, files and apps. Its display service says "Remote control is not supported on this device", which matches Apple's note that Device Hub can't control a physical Vision Pro yet. The server should try the iOS 27 path with pointer events on a real headset.
