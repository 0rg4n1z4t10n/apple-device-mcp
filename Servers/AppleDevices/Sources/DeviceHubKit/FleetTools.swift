import CoreGraphics
import Foundation
import IPhoneKit
import MCPKit

/// The one MCP server for every Apple device paired with this Mac: iPhone, iPad, Apple TV,
/// Apple Watch, Vision Pro. Each tool takes `device`; calls go to the best route for that
/// device's platform and fall back to the next one:
///
/// - Device Hub / CoreDevice (Xcode 27): input, screenshots, apps, links, clipboard, and every
///   other CoreDevice action or feature through the generic tools.
/// - WebDriverAgent (XCTest) on iPhone and iPad.
/// - QuickTime-style capture (CoreMediaIO) for any device macOS offers as a screen.
/// - The Apple TV helper: the Remote app's protocol (pyatv), its own developer tunnel and capture.
public final class FleetTools: ToolProvider {
    public let devicectl: Devicectl
    public let router: DeviceRouter
    public let baseConfig: ServerConfig
    public let appleTV: ChildMCP?
    private let lock = NSLock()
    private var perDevice: [String: IPhoneTools] = [:]
    let macs = RemoteMacs()
    private var devTools: [String: DevToolsClient] = [:]

    func devToolsClient(_ d: DeviceInfo) -> DevToolsClient? {
        guard let helper = appleTV?.executable else { return nil }
        guard let udid = d.udid else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let c = devTools[udid] { return c }
        let c = DevToolsClient(executable: DevToolsClient.executable(besideHelper: helper), udid: udid)
        guard c.isInstalled else { return nil }
        devTools[udid] = c
        return c
    }

    /// active_app, ui_tree and tap_element without WebDriverAgent, through the developer
    /// services' process list and accessibility service.
    func withoutWDA(_ short: String, _ d: DeviceInfo, _ args: Args, wdaError: ToolResult) async -> ToolResult {
        guard let c = devToolsClient(d) else { return wdaError }
        let why = String(wdaError.textContent.prefix(200))
        do {
            switch short {
            case "active_app":
                let r = try c.call("foreground", timeout: 90)
                let front = r["foreground"]?.arrayValue ?? []
                let o: JSONValue = ["device": .string(d.name), "frontmost": front.first ?? .null,
                                    "source": "the developer services' process list (WebDriverAgent isn't running)",
                                    "note": .string(front.isEmpty ? "The process list marked no app as in front; running apps are listed instead, and the Home Screen may be showing." : ""),
                                    "running_apps": front.isEmpty ? (r["running_apps"] ?? .null) : .null,
                                    "fields_seen": front.isEmpty ? (r["fields"] ?? .null) : .null]
                return .text(o.jsonString(pretty: true))
            case "ui_tree":
                let limit = min(max(try args.int("limit") ?? 80, 5), 300)
                let r = try c.call("ui_elements", params: ["limit": .int(limit), "seconds": 40], timeout: 120)
                let o: JSONValue = ["device": .string(d.name), "elements": r,
                                    "source": "the accessibility service, in the order VoiceOver reads them (labels and roles, no positions; WebDriverAgent isn't running). tap_element activates one by its label."]
                return .text(o.jsonString(pretty: true))
            case "tap_element":
                let text = try args.requireString("text")
                let r = try c.call("press_element", params: ["text": .string(text)], timeout: 120)
                return .text("Activated the element \((r["pressed"]?["label"]?.stringValue).map { "'\($0)'" } ?? "matching '\(text)'") through the accessibility service, as VoiceOver's double tap does (WebDriverAgent isn't running).")
            default:
                return wdaError
            }
        } catch {
            return .error("\(why)\nThe developer services couldn't do it either: \(error)")
        }
    }
    /// Makes the per-device touch tool set (tests can swap it). It shares this server's devicectl.
    public var makeTouchTools: (ServerConfig) -> IPhoneTools

    public let simctl: Simctl?
    private var wdaClients: [String: WDADriver] = [:]

    public init(config: ServerConfig = .fromEnvironment(), devicectl: Devicectl = Devicectl(), appleTV: ChildMCP? = nil, simctl: Simctl? = nil) {
        self.baseConfig = config
        self.devicectl = devicectl
        self.simctl = simctl
        self.router = DeviceRouter(devicectl: devicectl, simctl: simctl)
        self.appleTV = appleTV
        self.makeTouchTools = { IPhoneTools(config: $0, devicectl: devicectl) }
    }

    /// Where WebDriverAgent answers for simulators: the given URL, else its default port (a
    /// simulator shares the Mac's network).
    var simulatorWDA: URL { baseConfig.wdaURL ?? URL(string: "http://127.0.0.1:8100/")! }

    func wda(_ url: URL) -> WDADriver {
        lock.lock(); defer { lock.unlock() }
        if let w = wdaClients[url.absoluteString] { return w }
        let w = WDADriver(baseURL: url)
        wdaClients[url.absoluteString] = w
        return w
    }

    func requireSimctl() throws -> Simctl {
        guard let simctl else { throw ToolError("Simulator support is off.") }
        return simctl
    }

    // MARK: Tool list

    public var tools: [ToolDefinition] {
        Self.nativeTools + (appleTV?.tools() ?? [])
    }

    public static let instructions = """
    Sees and controls every Apple device paired with this Mac (iPhone, iPad, Apple TV, Apple Watch, \
    Vision Pro) natively, through the developer services Xcode 27's Device Hub uses, with fallbacks: \
    WebDriverAgent on iPhone and iPad, QuickTime-style capture for any device macOS offers as a \
    screen, and the Apple TV's Remote protocol (appletv_* tools). Start with list_devices, then pass \
    `device` (name or identifier) to any tool; with one device it can be left out. screenshot works \
    on every device; tap, swipe and the other touch tools on iPhone and iPad (coordinates are pixels \
    in that device's latest screenshot); remote presses Siri Remote buttons on an Apple TV; \
    type_text, press_button, open_app, open_url, clipboard and read_screen work where the device \
    supports them. Everything else Device Hub offers is reachable with device_details (features), \
    devicectl (any devicectl command), coredevice_action and coredevice_feature.
    """

    /// Touch tools renamed from the iPhone tool set, with the names they have here.
    static let renamed: [String: String] = {
        var m: [String: String] = [:]
        for d in IPhoneTools.all {
            let short = String(d.name.dropFirst("iphone_".count))
            switch d.name {
            case "iphone_list_devices": continue
            case "iphone_status": m[d.name] = "control_status"
            case "iphone_setup": m[d.name] = "phone_setup"
            default: m[d.name] = short
            }
        }
        return m
    }()

    static let shortToIPhone: [String: String] = Dictionary(uniqueKeysWithValues: renamed.map { ($1, $0) })

    /// Tools that also work on devices without a touch screen (routed by platform).
    static let anyPlatform: Set<String> = [
        "screenshot", "read_screen", "type_text", "press_button", "open_app", "list_apps", "close_app",
        "open_url", "clipboard", "wait", "self_check", "control_status", "home", "wait_for", "active_app",
    ]

    static let deviceProperty: JSONValue = ["type": "string", "description": "Device name or identifier from list_devices. Default: the only paired device."]

    static func withDevice(_ schema: JSONValue) -> JSONValue {
        guard case .object(var s) = schema else { return schema }
        var props = s["properties"]?.objectValue ?? [:]
        props["device"] = deviceProperty
        s["properties"] = .object(props)
        return .object(s)
    }

    static var touchTools: [ToolDefinition] {
        IPhoneTools.all.compactMap { d in
            guard let short = renamed[d.name] else { return nil }
            var t = d
            t.name = short
            t.inputSchema = withDevice(d.inputSchema)
            let general = d.description.replacingOccurrences(of: "the iPhone's", with: "the device's")
                .replacingOccurrences(of: "the iPhone", with: "the device")
            let generalNamed = Self.renameTools(general)
            if short == "press_button" {
                t.description = "Presses a hardware button. iPhone/iPad: home, volume_up, volume_down. Apple TV: any Siri Remote button (see remote). Apple Watch: crown (Digital Crown, also the crown tool) or side. Others: use hid_button."
                t.inputSchema = withDevice(IPhoneTools.schema(["button": ["type": "string", "description": "Button name."]], required: ["button"]))
            } else if anyPlatform.contains(short) {
                t.description = generalNamed
            } else {
                t.description = generalNamed + " (iPhone and iPad.)"
            }
            return t
        }
    }

    static func s(_ d: String) -> JSONValue { ["type": "string", "description": .string(d)] }
    static func b(_ d: String) -> JSONValue { ["type": "boolean", "description": .string(d)] }
    static func n(_ d: String) -> JSONValue { ["type": "number", "description": .string(d)] }
    static func schema(_ props: [String: JSONValue], required: [String] = []) -> JSONValue {
        withDevice(IPhoneTools.schema(props, required: required))
    }

    public static let tvButtons: [String: (UInt64, UInt64)] = [
        "up": (0x0C, 0x42), "down": (0x0C, 0x43), "left": (0x0C, 0x44), "right": (0x0C, 0x45),
        "select": (0x0C, 0x41), "menu": (0x0C, 0x40), "back": (0x0C, 0x40), "home": (0x0C, 0x223), "tv": (0x0C, 0x223),
        "play_pause": (0x0C, 0xCD), "volume_up": (0x0C, 0xE9), "volume_down": (0x0C, 0xEA), "mute": (0x0C, 0xE2),
        "power": (0x0C, 0x30), "siri": (0x0C, 0x221), "next": (0x0C, 0xB5), "previous": (0x0C, 0xB6),
    ]

    static let fleetTools: [ToolDefinition] = [
        ToolDefinition(name: "list_devices", title: "List devices",
                       description: "Lists every Apple device paired with this Mac (iPhone, iPad, Apple TV, Apple Watch, Vision Pro, Macs) with platform, OS, connection and the routes each offers; plus the screens macOS offers QuickTime-style. Apple TVs on the network that aren't paired in Xcode are found with appletv_discover.",
                       inputSchema: IPhoneTools.schema(["fresh": .object(["type": "boolean", "description": "Ask devicectl again instead of using the last few seconds' answer."]),
                                                        "include_capture": .object(["type": "boolean", "description": "Also list QuickTime-style capture screens (takes a few seconds the first time). Default true."])]),
                       readOnly: true),
        ToolDefinition(name: "device_details", title: "Device details",
                       description: "Everything devicectl reports about one device: hardware, OS, connection, Developer Mode, and the CoreDevice (Device Hub) features it offers. kind picks another devicectl info report: details (default), lockState, displays, ddiServices, apps, processes, files, appearance, audio, standby, voiceover, or any other report this Xcode's devicectl lists. Long reports are cut at 40,000 characters.",
                       inputSchema: schema(["kind": s("devicectl `device info` report. Default details."),
                                            "extra_args": ["type": "array", "items": ["type": "string"], "description": "More devicectl arguments, for example [\"--domain-type\", \"appDataContainer\"] for files."]]),
                       readOnly: true),
        ToolDefinition(name: "devicectl", title: "Run devicectl",
                       description: """
                       Runs any Xcode devicectl command on a device and returns its JSON answer. The device is added as --device unless the command already names one or targets no device. This reaches everything devicectl does, for example: \
                       ["device","info","processes"], ["device","process","launch","com.apple.Preferences"], ["device","process","signal","--pid","123","--signal","SIGKILL"], \
                       ["device","install","app","/path/App.app"], ["device","uninstall","app","com.example.app"], ["device","copy","from","--domain-type","appDataContainer","--domain-identifier","com.example.app","--source","Documents","--destination","/tmp/out"], \
                       ["device","orientation","set","landscapeLeft"], ["device","simulate","location", ...] (see devicectl_help), ["device","settings","appearance","--mode","dark","--text-size","large","--reduce-motion","on"], \
                       ["device","profile","install","/path/p.mobileconfig"], ["device","info","displays"], ["device","notification","post","--name","..."], ["device","sysdiagnose"], ["device","rename","--name","..."], ["manage","pair"], ["manage","ddis","update"]. \
                       Use devicectl_help to see the exact options of any command on this Mac's Xcode.
                       """,
                       inputSchema: schema(["args": ["type": "array", "items": ["type": "string"], "description": "devicectl arguments, without xcrun devicectl, --device or --json-output."],
                                            "stdin": s("Text to send on standard input (for example for pasteboard copy)."),
                                            "timeout": n("Seconds to wait, up to 900. Default 120."),
                                            "json": b("Ask for devicectl's JSON answer. Default true.")], required: ["args"])),
        ToolDefinition(name: "devicectl_help", title: "devicectl help",
                       description: "Shows devicectl's help for a command on this Mac's Xcode, for example [\"device\",\"capture\"] or [\"device\",\"simulate\",\"location\"].",
                       inputSchema: IPhoneTools.schema(["args": ["type": "array", "items": ["type": "string"], "description": "Command path; empty for the top level."]]),
                       readOnly: true),
        ToolDefinition(name: "coredevice_action", title: "CoreDevice action",
                       description: "Sends one CoreDevice action to the device through Xcode's CoreDeviceService, the layer under devicectl and Device Hub, and returns its output as JSON. For example the actions devicectl sends (devicectl --verbose shows them). A feature id from device_details isn't always an action; for common ones (getlockstate, listprocesses, listapps, getdisplayinfo) this falls back to devicectl. JSON maps to XPC; use {\"$uint64\":n}, {\"$data\":\"base64\"}, {\"$uuid\":\"...\"} for other types.",
                       inputSchema: schema(["action": s("Action identifier."), "input": ["type": "object", "description": "The action's input dictionary."],
                                            "timeout": n("Seconds, default 60.")], required: ["action"])),
        ToolDefinition(name: "coredevice_feature", title: "CoreDevice feature service",
                       description: "Opens a service socket for one CoreDevice feature on the device (the way Device Hub reaches the device's HID, display, screen capture and other daemons) and sends one message, as JSON mapped to XPC. With expect_reply it returns the device's answer. Examples: feature com.apple.coredevice.feature.remote.hid.button with {\"messageType\":\"IndigoButtonEvent\",\"featureIdentifier\":\"com.apple.coredevice.feature.remote.hid.button\",\"isBarrier\":false,\"payload\":{\"usagePage\":{\"$uint64\":12},\"usageCode\":{\"$uint64\":64},\"state\":{\"$uint64\":1}}}.",
                       inputSchema: schema(["feature": s("Feature identifier, for example com.apple.coredevice.feature.remote.hid.tvremote."),
                                            "message": ["type": "object", "description": "The message to send."],
                                            "expect_reply": b("Wait for the device's answer. Default true."),
                                            "timeout": n("Seconds, default 15.")], required: ["feature", "message"])),
        ToolDefinition(name: "remote", title: "Siri Remote",
                       description: "Presses Siri Remote buttons on an Apple TV: up, down, left, right, select, menu (back), home (TV button), play_pause, volume_up, volume_down, mute, power, siri, next, previous. route auto (default) uses the Remote app's protocol whenever the Apple TV is paired for it (appletv_pair_start), and Device Hub's HID service on tvOS 27 only when it isn't; the result says which was used. With Device Hub, menu and home are checked against the screen.",
                       inputSchema: schema(["buttons": ["type": "array", "items": ["type": "string"], "description": "Buttons to press in order."],
                                            "action": ["type": "string", "enum": ["single", "double", "hold"], "description": "single (default), double or hold (about 1 s, for context menus)."],
                                            "delay": n("Seconds between presses. Default 0.3."),
                                            "route": ["type": "string", "enum": ["auto", "remote", "devicehub"], "description": "auto (default): the Remote protocol, else Device Hub. remote or devicehub: only that one."],
                                            "screenshot_after": b("Return a screenshot afterwards. Default false.")], required: ["buttons"])),
        ToolDefinition(name: "remote_mac", title: "Remote Mac",
                       description: "Sees and controls another Mac through its own Screen Sharing (turn on Screen Sharing or Remote Management in its System Settings > General > Sharing), signed in with that Mac's account, which `apple-device-mcp mac-login HOST` keeps in this Mac's Keychain. action: status (sign-in methods offered, whether a sign-in is saved), screenshot, click, double_click, right_click, drag, scroll, type, key (with modifiers command, shift, option, control), clipboard (set its text), disconnect. x/y are pixels in the latest screenshot.",
                       inputSchema: IPhoneTools.schema([
                           "host": s("The Mac's name or address, with :port if not 5900."),
                           "action": ["type": "string", "enum": ["status", "screenshot", "click", "double_click", "right_click", "drag", "scroll", "type", "key", "clipboard", "disconnect"], "description": "What to do. Default screenshot."],
                           "x": n("Pixels in the latest screenshot."), "y": n("Pixels in the latest screenshot."),
                           "to_x": n("For drag: where to let go."), "to_y": n("For drag: where to let go."),
                           "direction": ["type": "string", "enum": ["up", "down", "left", "right"], "description": "For scroll. Default down."],
                           "amount": ["type": "integer", "description": "For scroll: wheel steps. Default 5."],
                           "text": s("For type and clipboard."),
                           "key": s("For key: a character or return, tab, escape, delete, forward_delete, arrows (up, down, left, right), home, end, page_up, page_down, f1-f12."),
                           "modifiers": ["type": "array", "items": ["type": "string"], "description": "For key: command, shift, option, control, fn."],
                           "max_dimension": n("For screenshot: longest side in pixels. Default 1600."),
                       ], required: ["host"])),
        ToolDefinition(name: "crown", title: "Digital Crown",
                       description: "Apple Watch (watchOS 27, through Device Hub): press the Digital Crown, double-press it, or turn it. Turning scrolls the screen by the amount given, as a swipe, since Device Hub's own crown events aren't confirmed yet. The side button is press_button side.",
                       inputSchema: schema(["action": ["type": "string", "enum": ["press", "double_press", "turn"], "description": "press (default), double_press, or turn."],
                                            "direction": ["type": "string", "enum": ["up", "down"], "description": "For turn: up scrolls toward the top, down (default) further down."],
                                            "amount": n("For turn: how far, in screenshot pixels. Default half the screen."),
                                            "screenshot_after": b("Return a screenshot afterwards. Default false.")])),
        ToolDefinition(name: "hid_button", title: "HID button",
                       description: "Sends any HID button (usage page and usage code) to any device through Device Hub's HID service, for buttons no other tool names: for example 0x0C/0x30 power, 0x0C/0xE9 volume up, 0x0C/0x40 menu/home, 0x0C/0x223 TV/home on Apple TV.",
                       inputSchema: schema(["usage_page": ["type": "integer", "description": "HID usage page, for example 12 (0x0C, consumer)."],
                                            "usage_code": ["type": "integer", "description": "HID usage code."],
                                            "hold": n("Seconds to hold. Default 0.08.")], required: ["usage_page", "usage_code"])),
        ToolDefinition(name: "quicktime_capture", title: "QuickTime-style capture",
                       description: "The picture of any device macOS offers as a screen the way QuickTime's New Movie Recording does (iPhone and iPad over USB, Apple TV over the network, and any other device that shows up), no Developer Mode needed. action: list (the screens), snapshot (one frame of a device's screen), stop (stop all captures). Needs Camera permission for the app running this server.",
                       inputSchema: schema(["action": ["type": "string", "enum": ["list", "snapshot", "stop"], "description": "Default snapshot."],
                                            "screen": s("Capture screen name or unique id from action list. Default: matched to device."),
                                            "format": ["type": "string", "enum": ["png", "jpeg"], "description": "Default jpeg."],
                                            "max_dimension": n("Longest side in pixels. Default 1568; 0 keeps full size.")])),
        ToolDefinition(name: "developer_disk_image", title: "Developer disk image",
                       description: "Shows the developer services the device's developer disk image offers, and with mount: true mounts or updates Xcode's disk image on it, as Xcode does when it connects. Device Hub's input and picture services come from Xcode 27's image.",
                       inputSchema: schema(["mount": b("Mount or update the disk image first. Default false.")])),
        ToolDefinition(name: "record_screen", title: "Record the screen",
                       description: "Records a device's screen to an MP4 file on this Mac through Device Hub (devicectl capture screenrecording, Xcode 27). Where the device refuses that, as an iPhone on iOS 27.3 did over Wi-Fi, it records from screenshots instead, at about one frame a second, and says so. Returns the file's path. Only the primary display can be recorded.",
                       inputSchema: schema(["seconds": n("How long to record, 1 to 600. Default 10."),
                                            "path": s("Where to save the .mp4. Default ~/Movies/apple-device-mcp/<device> <time>.mp4.")])),
        ToolDefinition(name: "carplay", title: "CarPlay display",
                       description: "The CarPlay screen of an iPhone connected to a car or CarPlay unit (Device Hub supports CarPlay for iPhones on a USB cable). action: displays (the iPhone's displays, CarPlay included, from devicectl), screenshot (the CarPlay display; needs Xcode 27's capture with a display option), open_url (opens a link or app on the CarPlay display). Input on the CarPlay display goes through coredevice_feature with the digitizer feature's target set to the display. Untested on a real car.",
                       inputSchema: schema(["action": ["type": "string", "enum": ["displays", "screenshot", "open_url"], "description": "Default displays."],
                                            "display": s("Display identifier from action displays. Default: the first display that isn't the iPhone's own."),
                                            "url": s("For open_url.")])),
        ToolDefinition(name: "pair_device", title: "Pair device",
                       description: "Pairs this Mac with a device in Xcode's CoreDevice (devicectl manage pair). An iPhone or iPad asks to Trust this Mac; an Apple TV, Apple Watch or Vision Pro shows a code (for Apple TV, appletv_developer_pair_start and appletv_developer_pair_finish pair with a PIN without Xcode).",
                       inputSchema: schema(["unpair": b("Remove the pairing instead. Default false.")])),
        ToolDefinition(name: "camera", title: "iPhone camera and microphone (Continuity Camera)",
                       description: "Uses an iPhone's camera or microphone through Continuity Camera. Actions: list (cameras, Desk View and microphones macOS offers), photo (returns the picture and saves the full-size JPEG), video (records seconds to a .mov, with the iPhone's microphone unless audio is false), audio (records seconds to an .m4a). The iPhone must be locked and near this Mac or on its cable, with Continuity Camera on; this ends Device Hub control of it and locks it first if it is unlocked (lock false leaves it). macOS asks once to allow the camera and microphone for Apple Device Camera. Only this tool ever opens a camera.",
                       inputSchema: schema(["action": ["type": "string", "enum": ["list", "photo", "video", "audio"], "description": "Default list."],
                                            "camera": s("Part of the camera's name as list shows it. Default: the device's, else the first iPhone camera."),
                                            "seconds": ["type": "number", "description": "For video and audio. Default 5, at most 600."],
                                            "desk_view": b("Use the Desk View camera (the desk in front of the Mac). Default false."),
                                            "audio": b("For video: record the iPhone's microphone too. Default true."),
                                            "lock": b("Lock the iPhone first if it is unlocked, as Continuity Camera needs. Default true."),
                                            "path": s("Where to save the file. Default: ~/Pictures/apple-device-mcp or ~/Movies/apple-device-mcp.")])),
        ToolDefinition(name: "sidecar", title: "Sidecar (iPad as a Mac display)",
                       description: "Uses an iPad as a second display for this Mac through Sidecar, as the Display menu does. Actions: list (iPads available and connected), status (connected iPads and their displays), connect, disconnect, arrange (put the iPad's display left, right, above or below the main display), recover (when Sidecar is stuck: quits the iPad's Sidecar service through Device Hub; the iPad must be paired in Xcode). The iPad must be unlocked and near the Mac or on its cable.",
                       inputSchema: schema(["action": ["type": "string", "enum": ["list", "status", "connect", "disconnect", "arrange", "recover"], "description": "Default list."],
                                            "ipad": s("The iPad's name as list shows it. Default: the only one."),
                                            "transport": ["type": "string", "enum": ["auto", "wired", "wifi", "peer_to_peer"], "description": "For connect. Default auto. wired needs the cable and stays wired until disconnected."],
                                            "position": ["type": "string", "enum": ["left", "right", "above", "below"], "description": "For arrange."]])),
    ]

    public static var nativeTools: [ToolDefinition] { fleetTools + touchTools }

    // MARK: Dispatch

    public func call(name: String, arguments: [String: JSONValue]) async -> ToolResult {
        if router.allowed != nil, let refusal = allowedRefusal(name, arguments) { return .error(refusal) }
        if let appleTV, name.hasPrefix(appleTV.prefix) {
            var args = arguments
            for (k, v) in args where v == .null { args.removeValue(forKey: k) }
            // Limited to some devices: the helper would otherwise find any Apple TV on the network.
            if router.allowed != nil, (args["device"]?.stringValue ?? "").isEmpty,
               let tv = try? router.devices().first(where: { $0.devicePlatform == .tvOS }) {
                args["device"] = .string(tv.name)
            }
            // The helper finds Apple TVs by name on the network: turn a list_devices identifier
            // or UDID into that name, and refuse a device that isn't an Apple TV.
            if let q = args["device"]?.stringValue, !q.isEmpty, let all = try? router.devices(),
               let d = all.first(where: { $0.identifier.caseInsensitiveCompare(q) == .orderedSame || ($0.udid ?? "").caseInsensitiveCompare(q) == .orderedSame || $0.name.caseInsensitiveCompare(q) == .orderedSame }) {
                guard d.devicePlatform == .tvOS else {
                    return .error("\(d.name) is \(d.devicePlatform.rawValue), not an Apple TV; the appletv_* tools only reach Apple TVs. Use the tools without the appletv_ prefix for it.")
                }
                args["device"] = .string(d.name)
            }
            return appleTV.call(String(name.dropFirst(appleTV.prefix.count)), arguments: args)
        }
        let args = Args(arguments)
        do {
            switch name {
            case "list_devices": return try await listDevices(args)
            case "device_details": return try deviceDetails(args)
            case "devicectl": return try runDevicectl(args)
            case "devicectl_help": return try devicectlHelp(args)
            case "coredevice_action":
                let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
                let action = try args.requireString("action")
                do {
                    let out = try CoreDeviceRequests.action(action, deviceIdentifier: d.identifier,
                                                            input: arguments["input"] ?? [:], timeout: min(try args.double("timeout") ?? 60, 600))
                    return .text(out.jsonString(pretty: true))
                } catch {
                    if let hit = Self.devicectlForFeature(action) {
                        let cmd = hit.0
                        if let kind = hit.1 {
                            let r = try devicectl.runAny(["device", "info", kind, "--device", d.identifier], timeout: 120, json: true)
                            if let result = r.json?["result"] {
                                let o: JSONValue = ["device": .string(d.name), "via": .string("devicectl device info \(kind)"),
                                                    "note": .string("CoreDeviceService didn't run \(action) directly (\(String(describing: error).prefix(200))), so this comes from devicectl."),
                                                    "result": result]
                                return .text(Self.capped(o.jsonString(pretty: true), hint: "Narrow it with device_details extra_args."))
                            }
                        }
                        throw ToolError("CoreDeviceService didn't run \(action): \(error). Feature ids aren't always actions; devicectl does this one: \(cmd).")
                    }
                    throw ToolError("\(error) Feature ids from device_details aren't always action ids; devicectl --verbose shows the actions it sends, and coredevice_feature talks to a feature's service directly.")
                }
            case "coredevice_feature":
                let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
                guard let message = arguments["message"], case .object = message else { throw ToolError("message must be an object.") }
                let out = try CoreDeviceRequests.feature(try args.requireString("feature"), deviceIdentifier: d.identifier, message: message,
                                                         expectReply: try args.bool("expect_reply") ?? true, timeout: min(try args.double("timeout") ?? 15, 120))
                return .text(out.jsonString(pretty: true))
            case "remote": return try await remote(args)
            case "crown": return try await crown(args, arguments)
            case "remote_mac": return try macs.call(args)
            case "hid_button":
                let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
                guard let page = try args.int("usage_page"), let code = try args.int("usage_code"), page >= 0, code >= 0 else {
                    throw ToolError("usage_page and usage_code are required whole numbers.")
                }
                try CoreDeviceRequests.pressButton(deviceIdentifier: d.identifier, usagePage: UInt64(page), usageCode: UInt64(code), hold: try args.double("hold") ?? 0.08)
                return .text("Pressed 0x\(String(page, radix: 16, uppercase: true))/0x\(String(code, radix: 16, uppercase: true)) on \(d.name).")
            case "quicktime_capture": return try await quickTime(args)
            case "developer_disk_image":
                let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
                return .text(try devicectl.ddiServices(device: d, mount: try args.bool("mount") ?? false).jsonString(pretty: true))
            case "carplay": return try await carPlay(args)
            case "record_screen": return try recordScreen(args)
            case "sidecar": return try sidecar(args)
            case "camera": return try await camera(args)
            case "pair_device":
                let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
                let unpair = try args.bool("unpair") ?? false
                let r = try devicectl.runAny(["manage", unpair ? "unpair" : "pair", "--device", d.identifier], timeout: 180, json: true)
                if r.status != 0 { throw ToolError("devicectl manage \(unpair ? "unpair" : "pair") failed: \((r.stderr.isEmpty ? r.stdout : r.stderr).prefix(800))") }
                return .text(unpair ? "Unpaired \(d.name)." : "Paired \(d.name) with this Mac.")
            default:
                guard let iphoneName = Self.shortToIPhone[name] else { return .error("Unknown tool \(name).") }
                return Self.withToolNames(try await touchOrRouted(short: name, iphoneName: iphoneName, args: args, arguments: arguments))
            }
        } catch let e as ToolError {
            return .error(e.message)
        } catch {
            return .error(String(describing: error))
        }
    }

    /// watchOS 27 offers Device Hub's digitizer: the touch tools drive the watch face.
    static func watchTakesTouch(_ d: DeviceInfo) -> Bool {
        d.devicePlatform == .watchOS && !d.isSimulator && d.capabilities.contains { $0.contains("remote.hid.digitizer") }
    }

    static let watchTouchTools: Set<String> = ["tap", "tap_text", "double_tap", "long_press", "swipe", "scroll", "wait_for", "read_screen", "screenshot"]

    func crown(_ args: Args, _ arguments: [String: JSONValue]) async throws -> ToolResult {
        let d = try router.resolve(try args.string("device") ?? "watchOS")
        guard d.devicePlatform == .watchOS else {
            throw ToolError("\(d.name) is \(d.devicePlatform.rawValue); the Digital Crown is on Apple Watch.")
        }
        let action = (try args.string("action") ?? "press").lowercased()
        var result: ToolResult
        switch action {
        case "press", "double_press":
            for i in 0..<(action == "double_press" ? 2 : 1) {
                if i > 0 { try await Task.sleep(nanoseconds: 150_000_000) }
                try withLink(d) { try CoreDeviceRequests.pressButton(deviceIdentifier: d.identifier, usagePage: 0x0C, usageCode: 0x40, hold: 0.08) }
            }
            result = .text(action == "press" ? "Pressed the Digital Crown on \(d.name)." : "Double-pressed the Digital Crown on \(d.name).")
        case "turn":
            guard Self.watchTakesTouch(d) else {
                throw ToolError("\(d.name) doesn't offer Device Hub touch input (watchOS 27 with Developer Mode), so the crown can't be turned from here.")
            }
            var a: [String: JSONValue] = ["direction": .string((try args.string("direction") ?? "down").lowercased() == "up" ? "up" : "down"),
                                          "device": .string(d.identifier)]
            if let amount = arguments["amount"] { a["amount"] = amount }
            result = await touchTools(for: d).call(name: "iphone_scroll", arguments: a)
            if result.isError { return Self.withToolNames(result) }
            result = .text("Turned the Digital Crown on \(d.name) (as a scroll on the screen).")
        default:
            throw ToolError("action must be press, double_press or turn.")
        }
        return try await withScreenshot(result, d, args: args, default: false)
    }

    /// With APPLE_DEVICE_MCP_ALLOWED_DEVICES set, the tools that reach a device without the
    /// device list (Mac-side capture, Sidecar, raw devicectl with its own --device) only take a
    /// device that is on it. The device list itself is already limited.
    func allowedRefusal(_ name: String, _ arguments: [String: JSONValue]) -> String? {
        let limit = "This server is limited to \(router.allowedDescription)."
        func check(_ key: String) -> String? {
            guard let v = arguments[key]?.stringValue, !v.isEmpty else {
                return "\(limit) Name the device (\(key)) for \(name)."
            }
            return router.isAllowed(name: v) ? nil : "\(limit) \(v) isn't one of them."
        }
        switch name {
        case "quicktime_capture":
            let action = arguments["action"]?.stringValue ?? "list"
            return action == "list" ? nil : (arguments["screen"] != nil ? check("screen") : check("device"))
        case "camera":
            let action = arguments["action"]?.stringValue ?? "list"
            return action == "list" ? nil : (arguments["camera"] != nil ? check("camera") : check("device"))
        case "sidecar":
            let action = arguments["action"]?.stringValue ?? "list"
            return ["list", "status"].contains(action) ? nil : check("ipad")
        case "remote_mac":
            return check("host")
        case "devicectl":
            let argv = (arguments["args"]?.arrayValue ?? []).compactMap(\.stringValue)
            if let i = argv.firstIndex(where: { $0 == "--device" || $0 == "-d" }), i + 1 < argv.count {
                return router.isAllowed(name: argv[i + 1]) ? nil : "\(limit) \(argv[i + 1]) isn't one of them."
            }
            return nil
        default:
            guard let appleTV, name.hasPrefix(appleTV.prefix) else { return nil }
            let tvs = (try? router.devices().filter { $0.devicePlatform == .tvOS }) ?? []
            if let q = arguments["device"]?.stringValue, !q.isEmpty {
                let known = tvs.contains { [$0.name, $0.identifier, $0.udid ?? ""].contains { $0.caseInsensitiveCompare(q) == .orderedSame } }
                return known || router.isAllowed(name: q) ? nil : "\(limit) \(q) isn't one of them."
            }
            return tvs.isEmpty ? "\(limit) None of them is an Apple TV." : nil
        }
    }

    static let renamePairs: [(String, String)] = renamed.sorted { $0.key.count > $1.key.count }.map { ($0.key, $0.value) }
    static func renameTools(_ t: String) -> String {
        guard t.contains("iphone_") else { return t }
        var u = t
        for (long, short) in renamePairs { u = u.replacingOccurrences(of: long, with: short) }
        return u
    }
    static func withToolNames(_ r: ToolResult) -> ToolResult {
        var out = r
        out.content = r.content.map { c in
            guard case .text(let t) = c else { return c }
            return .text(renameTools(t))
        }
        return out
    }

    // MARK: Per-device touch tools

    func touchTools(for d: DeviceInfo) -> IPhoneTools {
        lock.lock(); defer { lock.unlock() }
        if let t = perDevice[d.identifier] { return t }
        var c = baseConfig
        c.defaultDevice = d.identifier
        if d.isSimulator {
            c.backend = .wda
            c.wdaURL = simulatorWDA
        } else if !d.devicePlatform.canRunWebDriverAgent {
            c.backend = .coredevice
        }
        let t = makeTouchTools(c)
        perDevice[d.identifier] = t
        return t
    }

    /// The touch tool set for a device Xcode doesn't list, reached through a WebDriverAgent URL.
    func defaultTouchTools() -> IPhoneTools {
        lock.lock(); defer { lock.unlock() }
        if let t = perDevice["<wda-url>"] { return t }
        let t = makeTouchTools(baseConfig)
        perDevice["<wda-url>"] = t
        return t
    }

    func touchOrRouted(short: String, iphoneName: String, args: Args, arguments: [String: JSONValue]) async throws -> ToolResult {
        let query = try args.string("device") ?? baseConfig.defaultDevice
        let device: DeviceInfo
        do {
            device = try router.resolve(query)
        } catch let nf as DeviceRouter.NotFound {
            // A WebDriverAgent address given by hand (a simulator, or a port forwarded by hand)
            // works without Xcode knowing the device.
            if baseConfig.wdaURL != nil, query == nil || query == baseConfig.defaultDevice {
                return await defaultTouchTools().call(name: iphoneName, arguments: arguments)
            }
            // Not paired in Xcode: an Apple TV may still answer the Remote protocol.
            if let r = appleTVFallback(short: short, arguments: arguments, deviceName: query) { return r }
            throw ToolError(nf.description)
        } catch {
            if baseConfig.wdaURL != nil, query == nil || query == baseConfig.defaultDevice {
                return await defaultTouchTools().call(name: iphoneName, arguments: arguments)
            }
            throw error
        }
        var forward = arguments
        forward["device"] = .string(device.identifier)
        if device.isSimulator {
            return try await simulator(short: short, iphoneName: iphoneName, device: device, args: args, arguments: forward)
        }
        if device.devicePlatform.hasTouchScreen {
            if short == "press_button" { return await touchTools(for: device).call(name: "iphone_press_button", arguments: forward) }
            var r = await touchTools(for: device).call(name: iphoneName, arguments: forward)
            if r.isError, ["active_app", "ui_tree", "tap_element"].contains(short), r.textContent.contains("WebDriverAgent") {
                return await withoutWDA(short, device, args, wdaError: r)
            }
            if short == "control_status", !r.isError {
                let rec = captureSubcommand(containing: "record")
                r.content.append(.text(rec == nil
                    ? "Screen recording: this Xcode's devicectl has no recording command, so record_screen records from screenshots (about one frame a second)."
                    : "Screen recording: record_screen tries devicectl capture \(rec!) first; when the device refuses it, as iOS 27.3 did over Wi-Fi, it records from screenshots (about one frame a second)."))
            }
            return r
        }
        if Self.watchTakesTouch(device), Self.watchTouchTools.contains(short) {
            return await touchTools(for: device).call(name: iphoneName, arguments: forward)
        }
        let r = try await nonTouch(short: short, iphoneName: iphoneName, device: device, args: args, arguments: forward)
        if ["open_app", "close_app", "open_url"].contains(short), !r.isError, (try args.bool("screenshot_after")) ?? false,
           !r.content.contains(where: { if case .image = $0 { return true }; return false }) {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return await appendScreenshot(r, device)
        }
        return r
    }

    /// The Apple TV helper's tool for the same job, called with the device's name.
    func appleTVFallback(short: String, arguments: [String: JSONValue], deviceName: String?) -> ToolResult? {
        guard let appleTV, appleTV.isInstalled else { return nil }
        var a: [String: JSONValue] = [:]
        if let deviceName { a["device"] = .string(deviceName) }
        switch short {
        case "screenshot": return appleTV.call("screenshot", arguments: a)
        case "type_text":
            a["text"] = arguments["text"] ?? ""
            return appleTV.call("type_text", arguments: a)
        case "press_button":
            a["button"] = arguments["button"] ?? ""
            return appleTV.call("press", arguments: a)
        case "list_apps": return appleTV.call("list_apps", arguments: a)
        case "open_app":
            a["app"] = arguments["bundle_id"] ?? arguments["name"] ?? ""
            return appleTV.call("open_app", arguments: a)
        case "open_url":
            a["app"] = arguments["url"] ?? ""
            return appleTV.call("open_app", arguments: a)
        case "home":
            a["button"] = "home"
            return appleTV.call("press", arguments: a)
        default: return nil
        }
    }

    func nonTouch(short: String, iphoneName: String, device d: DeviceInfo, args: Args, arguments: [String: JSONValue]) async throws -> ToolResult {
        let platform = d.devicePlatform
        switch short {
        case "screenshot":
            return try await screenshot(d, args: args)
        case "read_screen", "wait_for":
            return try await readScreen(d, args: args, waitFor: short == "wait_for")
        case "type_text":
            let text = try args.requireString("text") + ((try args.bool("submit") ?? false) ? "\n" : "")
            do {
                let n = try withLink(d) { try CoreDeviceRequests.typeText(deviceIdentifier: d.identifier, text: text) }
                return .text("Typed \(n) characters on \(d.name) through Device Hub's keyboard.")
            } catch {
                if platform == .tvOS, let r = appleTVFallback(short: short, arguments: arguments, deviceName: d.name), !r.isError { return r }
                throw ToolError("Typing on \(d.name) through Device Hub failed: \(error)")
            }
        case "press_button", "home":
            let button = short == "home" ? "home" : try args.requireString("button")
            if platform == .tvOS {
                return try await remote(Args(["buttons": .array([.string(button)]), "device": .string(d.identifier),
                                              "screenshot_after": arguments["screenshot_after"] ?? false]))
            }
            let map: [String: (UInt64, UInt64)] = ["home": (0x0C, 0x40), "menu": (0x0C, 0x40), "crown": (0x0C, 0x40), "volume_up": (0x0C, 0xE9), "volume_down": (0x0C, 0xEA),
                                                   "power": (0x0C, 0x30), "side": (0x0C, 0x30), "mute": (0x0C, 0xE2)]
            guard let (page, code) = map[button.lowercased()] ?? Self.tvButtons[button.lowercased()] else {
                throw ToolError("Unknown button \(button) for \(platform.rawValue); use hid_button with a usage page and code.")
            }
            try withLink(d) { try CoreDeviceRequests.pressButton(deviceIdentifier: d.identifier, usagePage: page, usageCode: code, hold: 0.08) }
            return .text("Pressed \(button) on \(d.name).")
        case "open_app", "list_apps", "close_app", "open_url", "clipboard", "wait":
            // devicectl-based; the per-device tool set works on any platform for these.
            if short == "open_app", let n = try args.string("name"), try args.string("bundle_id") == nil {
                let apps = try devicectl.listApps(device: d)
                guard let app = DevicectlParser.findApp(apps, query: n) else { throw ToolError("No app named \(n) on \(d.name). Use list_apps.") }
                try devicectl.launch(bundleId: app.bundleIdentifier, device: d, terminateExisting: false)
                return .text("Opened \(app.name ?? app.bundleIdentifier) on \(d.name).")
            }
            if short == "open_app", let bid = try args.string("bundle_id") {
                try devicectl.launch(bundleId: bid, device: d, terminateExisting: false)
                return .text("Opened \(bid) on \(d.name).")
            }
            let r = await touchTools(for: d).call(name: iphoneName, arguments: arguments)
            guard r.isError, platform == .tvOS else { return r }
            let alt = appleTVFallback(short: short, arguments: arguments, deviceName: d.name)
            if let alt, !alt.isError { return alt }
            if short == "open_url" {
                // tvOS has no web browser: a link opens only in an app that registered it.
                return .error("""
                    \(d.name) didn't open the link. tvOS has no web browser, so an https link only opens if an installed app claims it, and other links need the scheme of an installed app (open_app opens apps by name).
                    Device Hub said: \(r.textContent.prefix(400))
                    \(alt.map { "Remote protocol: \($0.textContent.prefix(400))" } ?? "")
                    """)
            }
            if let alt { return ToolResult(content: r.content + alt.content, isError: true) }
            return r
        case "ui_tree" where platform == .tvOS, "alert" where platform == .tvOS:
            // WebDriverAgent's tvOS runner reads the focus-based element tree.
            return await touchTools(for: d).call(name: iphoneName, arguments: arguments)
        case "control_status", "self_check":
            return .text(try routeReport(d).jsonString(pretty: true))
        case "active_app":
            // The frontmost app: the Apple TV's Remote protocol knows it. Device Hub only lists
            // running processes, which is said plainly rather than passed off as the answer.
            var notes: [String] = []
            if platform == .tvOS, let appleTV, appleTV.isInstalled {
                let st = appleTV.call("status", arguments: ["device": .string(d.name)], timeout: 60)
                if !st.isError, let j = try? JSONValue.parse(Data(st.textContent.utf8)), let app = j["app"], app != .null {
                    return .text((["frontmost": app, "device": .string(d.name), "source": "Remote protocol"] as JSONValue).jsonString(pretty: true))
                }
                notes.append("The Remote protocol didn't say which app is in front (\(st.isError ? String(st.textContent.prefix(300)) : "no app reported")); pair it with appletv_pair_start (companion) to get the frontmost app.")
            }
            let r = try devicectl.runAny(["device", "info", "processes", "--device", d.identifier], timeout: 60, json: true)
            let procs = r.json?["result"]?["runningProcesses"] ?? r.json?["result"] ?? .null
            var o: [String: JSONValue] = ["frontmost": .null, "device": .string(d.name),
                                          "note": .string((["Device Hub lists running processes, not which one is in front."] + notes).joined(separator: " ")),
                                          "runningProcesses": procs]
            if r.json == nil { o["devicectl"] = .string(String((r.stderr.isEmpty ? r.stdout : r.stderr).prefix(400))) }
            return .text(JSONValue.object(o).jsonString(pretty: true))
        default:
            throw ToolError("\(short) needs a touch screen (iPhone or iPad); \(d.name) is \(platform.rawValue). Use screenshot, \(platform == .tvOS ? "remote, " : "")press_button, hid_button, type_text or coredevice_feature instead.")
        }
    }

    /// Runs a Device Hub request, and when the device's developer link (tunnel) is down,
    /// brings it up through devicectl and tries once more.
    func withLink<T>(_ d: DeviceInfo, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            let text = String(describing: error).lowercased()
            guard text.contains("connectivity") || text.contains("4000") || text.contains("tunnel") || text.contains("not connected") else { throw error }
            devicectl.warmUp(device: d)
            return try body()
        }
    }

    // MARK: Simulators

    static let wdaTVButtons: [String: String] = [
        "up": "up", "down": "down", "left": "left", "right": "right", "select": "select", "menu": "menu", "back": "menu",
        "home": "home", "tv": "home", "play_pause": "playpause", "playpause": "playpause",
    ]

    func pressSimulatorButton(_ w: WDADriver, _ b: String, action: String) async throws {
        guard let name = Self.wdaTVButtons[b.lowercased()] else {
            throw ToolError("WebDriverAgent can press up, down, left, right, select, menu, home and play_pause on an Apple TV simulator, not \(b).")
        }
        if action == "hold" {
            try await w.pressButton(named: name, duration: 1.0)
            return
        }
        for _ in 0..<(action == "double" ? 2 : 1) { try await w.pressButton(named: name) }
    }

    func withScreenshot(_ r: ToolResult, _ d: DeviceInfo, args: Args, default on: Bool) async throws -> ToolResult {
        guard !r.isError, (try args.bool("screenshot_after")) ?? on else { return r }
        try await Task.sleep(nanoseconds: 800_000_000)
        var out = r
        if let shot = try? await screenshot(d, args: Args([:])) { out.content.append(contentsOf: shot.content) }
        return out
    }

    /// A booted simulator: simctl for what it offers, WebDriverAgent in the simulator for input.
    func simulator(short: String, iphoneName: String, device d: DeviceInfo, args: Args, arguments: [String: JSONValue]) async throws -> ToolResult {
        let sim = try requireSimctl()
        let udid = d.identifier
        guard d.isConnected || short == "device_details" else {
            throw ToolError("\(d.name) is a simulator that isn't running. Start it in Xcode or the Simulator app (or: xcrun simctl boot \(udid)), then try again.")
        }
        let p = d.devicePlatform
        let touch = p.hasTouchScreen
        func app(_ args: Args) throws -> String {
            if let b = try args.string("bundle_id") { return b }
            let n = try args.string("name") ?? args.string("app") ?? ""
            guard !n.isEmpty else { throw ToolError("Give name or bundle_id.") }
            guard let a = DevicectlParser.findApp(try sim.listApps(udid), query: n) else { throw ToolError("No app named \(n) on \(d.name). Use list_apps.") }
            return a.bundleIdentifier
        }
        switch short {
        case "open_url":
            let url = try args.requireString("url")
            try sim.openURL(udid, url)
            return try await withScreenshot(.text("Opened \(url) on \(d.name)."), d, args: args, default: false)
        case "clipboard":
            // simctl first; WebDriverAgent's pasteboard when simctl's times out.
            if let text = try args.string("text") {
                do {
                    try sim.copy(udid, text)
                } catch {
                    guard touch || p == .tvOS else { throw error }
                    try await wda(simulatorWDA).setPasteboard(text)
                }
                return .text("Put \(text.count) characters on \(d.name)'s clipboard.")
            }
            let text: String
            do {
                text = try sim.paste(udid)
            } catch {
                guard touch || p == .tvOS else { throw error }
                text = try await wda(simulatorWDA).pasteboardText()
            }
            return .text(JSONValue.object(["device": .string(d.name), "text": .string(text)]).jsonString())
        case "list_apps":
            var apps = try sim.listApps(udid)
            if let f = try args.string("filter") {
                apps = apps.filter { ($0.name ?? "").localizedCaseInsensitiveContains(f) || $0.bundleIdentifier.localizedCaseInsensitiveContains(f) }
            }
            return .text(JSONValue.array(apps.map(\.json)).jsonString())
        case "open_app":
            let bid = try app(args)
            try sim.launch(udid, bid)
            return try await withScreenshot(.text("Opened \(bid) on \(d.name)."), d, args: args, default: true)
        case "close_app":
            let bid = try app(args)
            try sim.terminate(udid, bid)
            return try await withScreenshot(.text("Quit \(bid) on \(d.name)."), d, args: args, default: false)
        case "screenshot":
            if touch {
                let r = await touchTools(for: d).call(name: iphoneName, arguments: arguments)
                if !r.isError { return r }
            }
            return try await screenshot(d, args: args)
        case "read_screen", "wait_for":
            if touch {
                let r = await touchTools(for: d).call(name: iphoneName, arguments: arguments)
                if !r.isError || short == "wait_for" { return r }
            }
            return try await readScreen(d, args: args, waitFor: short == "wait_for")
        case "press_button", "home":
            if p == .tvOS {
                let b = short == "home" ? "home" : try args.requireString("button")
                return try await remote(Args(["buttons": .array([.string(b)]), "device": .string(udid),
                                              "screenshot_after": arguments["screenshot_after"] ?? false]))
            }
            if touch { return await touchTools(for: d).call(name: iphoneName, arguments: arguments) }
            throw ToolError("\(d.name) is a \(p.rawValue) simulator; WebDriverAgent doesn't run there, so it has no button input.")
        case "type_text" where p == .tvOS:
            let text = try args.requireString("text")
            try await wda(simulatorWDA).typeText(text + ((try args.bool("submit") ?? false) ? "\n" : ""))
            return .text("Typed \(text.count) characters on \(d.name) through WebDriverAgent.")
        case "ui_tree" where p == .tvOS, "alert" where p == .tvOS, "tap_element" where p == .tvOS:
            return await touchTools(for: d).call(name: iphoneName, arguments: arguments)
        case "control_status", "self_check":
            return .text(try routeReport(d).jsonString(pretty: true))
        default:
            if touch { return await touchTools(for: d).call(name: iphoneName, arguments: arguments) }
            throw ToolError("\(short) needs a touch screen (iPhone or iPad); \(d.name) is a \(p.rawValue) simulator.")
        }
    }

    // MARK: Seeing any device

    func screenshot(_ d: DeviceInfo, args: Args) async throws -> ToolResult {
        let (image, route) = try await grab(d)
        let format = ImageFormat(rawValue: try args.string("format") ?? "png") ?? .png
        let maxDim = try args.double("max_dimension") ?? baseConfig.maxDimension
        let out = resized(image, maxDimension: maxDim)
        let data = try ImageCodec.encode(out, format: format)
        return ToolResult(content: [.image(data: data, mimeType: format.mimeType), .text("\(d.name) (\(d.devicePlatform.rawValue)), \(out.width)x\(out.height), via \(route).")])
    }

    func resized(_ image: CGImage, maxDimension: Double) -> CGImage {
        let longest = Double(max(image.width, image.height))
        guard maxDimension > 0, longest > maxDimension else { return image }
        let k = maxDimension / longest
        return ImageCodec.resize(image, width: max(1, Int(Double(image.width) * k)), height: max(1, Int(Double(image.height) * k))) ?? image
    }

    /// Device Hub screenshot first, then QuickTime-style capture, then (Apple TV) the helper.
    func grab(_ d: DeviceInfo) async throws -> (CGImage, String) {
        if d.isSimulator {
            return (try ImageCodec.decode(try requireSimctl().screenshot(d.identifier)), "simctl screenshot")
        }
        var why: [String] = []
        do {
            let png = try devicectl.screenshot(device: d)
            return (try ImageCodec.decode(png), "Device Hub screen capture")
        } catch { why.append("Device Hub: \(error)") }
        do {
            let img = try await QuickTimeCapture.session(for: d.udid ?? d.name).frame(udid: d.udid, name: d.name, timeout: 8)
            return (img, "QuickTime-style capture")
        } catch { why.append("QuickTime-style capture: \(error)") }
        if d.devicePlatform == .tvOS, let r = appleTVFallback(short: "screenshot", arguments: [:], deviceName: d.name), !r.isError {
            for case let .image(data, _) in r.content {
                if let img = try? ImageCodec.decode(data) { return (img, "Apple TV helper") }
            }
        }
        throw ToolError("Couldn't see \(d.name)'s screen. " + why.joined(separator: " "))
    }

    func readScreen(_ d: DeviceInfo, args: Args, waitFor: Bool) async throws -> ToolResult {
        let fast = try args.bool("fast") ?? false
        let deadline = Date().addingTimeInterval(min(try args.double("timeout") ?? 10, 60))
        let target = try args.string("text")
        let gone = try args.bool("gone") ?? false
        while true {
            let (image, route) = try await grab(d)
            let space = Size(width: Double(image.width), height: Double(image.height))
            let items = try TextRecognizer.recognize(image, space: space, fast: fast)
            let hit = target.map { t in items.contains { $0.text.localizedCaseInsensitiveContains(t) } }
            if !waitFor || hit == nil || hit! != gone || Date() >= deadline {
                var o: [String: JSONValue] = ["device": .string(d.name), "route": .string(route),
                                              "size": ["width": .int(image.width), "height": .int(image.height)],
                                              "text": .array(items.map(\.json))]
                if waitFor, let hit { o["found"] = .bool(hit) }
                var content: [ToolContent] = [.text(JSONValue.object(o).jsonString())]
                let includeShot = try args.bool("include_screenshot") ?? false
                if waitFor || includeShot {
                    content.insert(.image(data: try ImageCodec.encode(resized(image, maxDimension: 1568), format: .jpeg), mimeType: "image/jpeg"), at: 0)
                }
                return ToolResult(content: content)
            }
            try await Task.sleep(nanoseconds: 700_000_000)
        }
    }

    func quickTime(_ args: Args) async throws -> ToolResult {
        switch try args.string("action") ?? "snapshot" {
        case "list":
            let screens = await USBScreenCapture.list(wait: 8)
            return .text(JSONValue.array(screens.map { .object($0.mapValues { .string($0) }) }).jsonString(pretty: true))
        case "stop":
            QuickTimeCapture.stopAll()
            return .text("Stopped every QuickTime-style capture.")
        default:
            var udid: String?, name: String?
            if let screen = try args.string("screen") {
                name = screen
                udid = screen
            } else {
                let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
                udid = d.udid
                name = d.name
            }
            let img = try await QuickTimeCapture.session(for: udid ?? name ?? "default").frame(udid: udid, name: name, timeout: 12)
            let format = ImageFormat(rawValue: try args.string("format") ?? "jpeg") ?? .jpeg
            let out = resized(img, maxDimension: try args.double("max_dimension") ?? 1568)
            return ToolResult(content: [.image(data: try ImageCodec.encode(out, format: format), mimeType: format.mimeType),
                                        .text("\(name ?? "screen"), \(img.width)x\(img.height) captured, sent \(out.width)x\(out.height).")])
        }
    }

    func recordScreen(_ args: Args) throws -> ToolResult {
        let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
        if d.isSimulator {
            let seconds = min(max(try args.double("seconds") ?? 10, 1), 600)
            let path = (try args.string("path")).map { ($0 as NSString).expandingTildeInPath }
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("\(d.name) \(Int(Date().timeIntervalSince1970)).mp4").path
            try requireSimctl().record(d.identifier, seconds: seconds, to: path)
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            return .text("Recorded \(Int(seconds)) s of \(d.name)'s screen to \(path) (\(size / 1024) KB).")
        }
        let seconds = min(max(try args.double("seconds") ?? 10, 1), 600)
        let path: String
        if let p = try args.string("path") {
            path = (p as NSString).expandingTildeInPath
        } else {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/apple-device-mcp")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            path = dir.appendingPathComponent("\(d.name) \(f.string(from: Date())).mp4").path
        }
        let sub = captureSubcommand(containing: "record") ?? "screenrecording"
        let r = try devicectl.runAny(["device", "capture", sub, "--device", d.identifier, "--destination", path,
                                      "--duration", String(Int(seconds.rounded()))], timeout: seconds + 90, json: true)
        guard r.status == 0, FileManager.default.fileExists(atPath: path) else {
            let why = String((r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
            do {
                let made = try ScreenshotRecorder.record(seconds: seconds, to: path) {
                    try ImageCodec.decode(try devicectl.screenshot(device: d))
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
                return .text("\(d.name) has no screen recording through devicectl (\(why)), so I recorded \(Int(seconds)) s from \(made.frames) screenshots instead, about \(String(format: "%.1f", Double(made.frames) / seconds)) frames a second, to \(path) (\(size / 1024) KB, \(made.size.0)x\(made.size.1)).")
            } catch {
                let subs = captureSubcommands()
                throw ToolError("devicectl couldn't record \(d.name)'s screen with 'device capture \(sub)'\(subs.isEmpty ? "" : " (this Xcode's capture commands: \(subs.joined(separator: ", ")))"): \(why). Recording from screenshots failed too: \(error)")
            }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        return .text("Recorded \(Int(seconds)) s of \(d.name)'s screen to \(path) (\(size / 1024) KB).")
    }

    private var helpSubs: [String: [String]] = [:]

    /// The subcommands of `devicectl device capture` in this Xcode, read from its help.
    func captureSubcommands() -> [String] { subcommands(["device", "capture"]) }

    func subcommands(_ path: [String]) -> [String] {
        let key = path.joined(separator: " ")
        lock.lock()
        if let cached = helpSubs[key] { lock.unlock(); return cached }
        lock.unlock()
        let subs = (try? devicectl.runAny(path + ["--help"], timeout: 30, json: false)).map { Self.parseSubcommands($0.stdout + "\n" + $0.stderr) } ?? []
        lock.lock(); helpSubs[key] = subs; lock.unlock()
        return subs
    }

    /// The SUBCOMMANDS section of devicectl's help: one name per line at the section's own
    /// indentation; deeper lines continue a description.
    static func parseSubcommands(_ help: String) -> [String] {
        var subs: [String] = []
        var inSubs = false
        var indent: Int?
        for line in help.components(separatedBy: "\n") {
            if line.uppercased().hasPrefix("SUBCOMMANDS") { inSubs = true; continue }
            guard inSubs else { continue }
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { if !subs.isEmpty { break } else { continue } }
            guard line.hasPrefix(" ") else { break }
            let lead = line.prefix { $0 == " " }.count
            if indent == nil { indent = lead }
            guard lead == indent, let word = t.split(separator: " ").first,
                  word.first?.isLetter == true, word.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { continue }
            subs.append(String(word))
        }
        return subs
    }

    func captureSubcommand(containing word: String) -> String? {
        captureSubcommands().first { $0.lowercased().contains(word) }
    }

    // MARK: Sidecar

    func sidecar(_ args: Args) throws -> ToolResult {
        let action = (try args.string("action") ?? "list").lowercased()
        let name = try args.string("ipad")
        func list(_ ds: [Sidecar.Device]) -> JSONValue {
            .array(ds.map { d in
                var o: [String: JSONValue] = ["name": .string(d.name)]
                if let i = d.identifier { o["identifier"] = .string(i) }
                if let m = d.model { o["model"] = .string(m) }
                return .object(o)
            })
        }
        switch action {
        case "list", "status":
            let o: JSONValue = ["available": list(try Sidecar.available()), "connected": list(try Sidecar.connected()),
                                "displays": .array(Sidecar.displays().map(Sidecar.describe))]
            return .text(o.jsonString(pretty: true))
        case "connect":
            let d = try Sidecar.find(name, in: try Sidecar.available())
            let t: Sidecar.Transport
            switch (try args.string("transport") ?? "auto").lowercased() {
            case "wired", "cable", "usb": t = .wired
            case "wifi", "wi-fi", "infrastructure": t = .wifi
            case "peer_to_peer", "awdl": t = .peerToPeer
            default: t = .auto
            }
            try Sidecar.connect(d, transport: t)
            return .text("\(d.name) is now a display of this Mac.\n" + JSONValue.array(Sidecar.displays().map(Sidecar.describe)).jsonString(pretty: true))
        case "disconnect":
            let d = try Sidecar.find(name, in: try Sidecar.connected())
            try Sidecar.disconnect(d)
            return .text("Disconnected \(d.name) from Sidecar.")
        case "arrange":
            let pos = try args.requireString("position")
            guard let id = Sidecar.displays().first else { throw ToolError("No Sidecar display is connected. Use sidecar connect first.") }
            try Sidecar.arrange(id, position: pos)
            return .text("Moved the iPad's display \(pos) of the main display.\n" + Sidecar.describe(id).jsonString(pretty: true))
        case "recover":
            // The iPad's SidecarRelay can wedge; quitting it through Device Hub resets Sidecar.
            let query = try args.string("device") ?? name ?? "iPadOS"
            let d = try router.resolve(query)
            guard d.devicePlatform == .iPadOS else { throw ToolError("\(d.name) isn't an iPad. Pass device with the iPad's name from list_devices.") }
            let r = try devicectl.runAny(["device", "info", "processes", "--device", d.identifier], timeout: 60, json: true)
            let procs = r.json?["result"]?["runningProcesses"]?.arrayValue ?? []
            guard let p = procs.first(where: { ($0["executable"]?.stringValue ?? "").contains("SidecarRelay") }),
                  let pid = p["processIdentifier"]?.intValue else {
                return .text("SidecarRelay isn't running on \(d.name), so there was nothing to reset. Try sidecar connect.")
            }
            var k = try devicectl.runAny(["device", "process", "terminate", "--device", d.identifier, "--pid", String(pid), "--kill"], timeout: 60, json: true)
            if k.status != 0 { k = try devicectl.runAny(["device", "process", "terminate", "--device", d.identifier, "--pid", String(pid)], timeout: 60, json: true) }
            if k.status != 0 { throw ToolError("devicectl couldn't quit SidecarRelay on \(d.name): \((k.stderr.isEmpty ? k.stdout : k.stderr).prefix(500))") }
            return .text("Quit SidecarRelay (pid \(pid)) on \(d.name); iPadOS starts it again. Try sidecar connect now.")
        default:
            throw ToolError("action must be list, status, connect, disconnect, arrange or recover.")
        }
    }

    // MARK: CarPlay and other secondary displays

    /// devicectl's `device info displays` answer.
    func displays(_ d: DeviceInfo) throws -> [JSONValue] {
        let r = try devicectl.runAny(["device", "info", "displays", "--device", d.identifier], timeout: 60, json: true)
        guard let result = r.json?["result"] else {
            throw ToolError("devicectl couldn't list \(d.name)'s displays: \((r.stderr.isEmpty ? r.stdout : r.stderr).prefix(600))")
        }
        return result["displays"]?.arrayValue ?? result.arrayValue ?? [result]
    }

    /// A display's identifier as devicectl names it, from the fields devicectl uses.
    static func displayID(_ j: JSONValue) -> String? {
        for k in ["uniqueID", "uniqueId", "displayUniqueID", "identifier", "displayIdentifier", "uuid", "displayID", "id", "name"] {
            if let s = j[k]?.stringValue { return s }
            if let i = j[k]?.intValue { return String(i) }
        }
        return nil
    }

    static func isMainDisplay(_ j: JSONValue) -> Bool {
        let text = j.jsonString().lowercased()
        if text.contains("carplay") || text.contains("external") { return false }
        // The phone's own panel: devicectl calls it "LCD" on iPhones.
        return text.contains("\"ismain\":true") || text.contains("\"main\"") || text.contains("builtin") || text.contains("built-in")
            || text.contains("\"lcd\"") || text.contains("\"lcd ") || displayID(j)?.lowercased() == "lcd"
    }

    static func carPlayDisplay(_ list: [JSONValue]) -> String? {
        guard list.count > 1 else { return nil }
        if let c = list.first(where: { $0.jsonString().lowercased().contains("carplay") }) { return displayID(c) }
        return list.first(where: { !isMainDisplay($0) }).flatMap(displayID)
    }

    /// The option name a devicectl command takes for a display, read from its help.
    func displayOption(_ command: [String]) -> String? {
        guard let r = try? devicectl.runAny(command + ["--help"], timeout: 30, json: false) else { return nil }
        let help = r.stdout + r.stderr
        for opt in ["--display-unique-id", "--display-id", "--display-identifier", "--display "] where help.contains(opt) {
            return opt.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    func carPlay(_ args: Args) async throws -> ToolResult {
        let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
        let action = try args.string("action") ?? "displays"
        let list = try displays(d)
        if action == "displays" {
            return .text(JSONValue.object(["device": .string(d.name), "displays": .array(list)]).jsonString(pretty: true))
        }
        let chosen = try args.string("display") ?? Self.carPlayDisplay(list)
        guard let display = chosen else {
            throw ToolError("\(d.name) has no CarPlay display right now: it shows only its own screen. Connect it to a CarPlay car or head unit (USB or wireless) and try again. Displays devicectl lists: \(JSONValue.array(list).jsonString())")
        }
        switch action {
        case "screenshot":
            let cmd = ["device", "capture", "screenshot"]
            guard let opt = displayOption(cmd) else {
                throw ToolError("This Xcode's devicectl capture screenshot has no display option, so only the iPhone's own screen can be captured.")
            }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("apple-device-mcp-carplay-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let r = try devicectl.runAny(cmd + ["--device", d.identifier, opt, display, "--destination", tmp.path], timeout: 60, json: false)
            guard r.status == 0, let data = try? Data(contentsOf: tmp) else {
                throw ToolError("devicectl couldn't capture display \(display): \((r.stderr.isEmpty ? r.stdout : r.stderr).prefix(600))")
            }
            return ToolResult(content: [.image(data: data, mimeType: "image/png"), .text("CarPlay display \(display) of \(d.name).")])
        case "open_url":
            let url = try args.requireString("url")
            let cmd = ["device", "process", "openURL"]
            guard let opt = displayOption(cmd) else { throw ToolError("This Xcode's devicectl can't open links on another display.") }
            let r = try devicectl.runAny(cmd + ["--device", d.identifier, opt, display, url, "--activate"], timeout: 60, json: true)
            if r.status != 0 { throw ToolError("devicectl couldn't open \(url) on display \(display): \((r.stderr.isEmpty ? r.stdout : r.stderr).prefix(600))") }
            return .text("Opened \(url) on \(d.name)'s display \(display).")
        default:
            throw ToolError("action must be displays, screenshot or open_url.")
        }
    }

    // MARK: Apple TV remote

    func remote(_ args: Args) async throws -> ToolResult {
        let buttons: [String] = (args.raw["buttons"]?.arrayValue ?? []).compactMap(\.stringValue).map { $0.lowercased() }
        guard !buttons.isEmpty else { throw ToolError("buttons must list at least one button.") }
        let action = try args.string("action") ?? "single"
        let delay = min(max(try args.double("delay") ?? 0.3, 0), 5)
        // With no device named, the remote means the one Apple TV, never another device.
        let query = try args.string("device") ?? "tvOS"
        var device: DeviceInfo?
        var why = ""
        do { device = try router.resolve(query) } catch { why = String(describing: error) }
        if let d = device, d.devicePlatform != .tvOS {
            throw ToolError("\(d.name) is \(d.devicePlatform.rawValue), not an Apple TV, so nothing was pressed. Use press_button for its buttons.")
        }
        if let d = device, d.isSimulator {
            let w = wda(simulatorWDA)
            for (i, b) in buttons.enumerated() {
                try await pressSimulatorButton(w, b, action: action)
                if i + 1 < buttons.count { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            }
            return try await afterRemote(.text("Pressed \(buttons.joined(separator: ", ")) on \(d.name) through WebDriverAgent."), d, args)
        }
        let route = (try args.string("route") ?? "auto").lowercased()
        guard ["auto", "remote", "devicehub"].contains(route) else { throw ToolError("route must be auto, remote or devicehub.") }
        if route != "devicehub", let appleTV, appleTV.isInstalled {
            var out: [ToolContent] = []
            var failed: ToolResult?
            for (i, b) in buttons.enumerated() {
                var a: [String: JSONValue] = ["button": .string(b), "action": .string(action), "route": "remote"]
                if let n = try device?.name ?? args.string("device") { a["device"] = .string(n) }
                let r = appleTV.call("press", arguments: a)
                if r.isError { failed = r; break }
                out.append(contentsOf: r.content)
                if i + 1 < buttons.count { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            }
            if failed == nil {
                let res = ToolResult(content: out + [.text("Pressed \(buttons.joined(separator: ", ")) through the Remote protocol.")])
                if let d = device { return try await afterRemote(res, d, args) }
                return res
            }
            if !out.isEmpty || route == "remote" { return ToolResult(content: out + (failed?.content ?? []), isError: true) }
            why = "Remote protocol: \(failed?.textContent.prefix(300) ?? "")"
        }
        guard let d = device, CoreDeviceRequests.frameworkAvailable, route != "remote" else {
            throw ToolError("Couldn't press the Apple TV's buttons. \(why.isEmpty ? "Pair it for the Remote protocol with appletv_pair_start." : why)")
        }
        let checked: Set<String> = ["menu", "back", "home", "tv"]
        var notes: [String] = []
        do {
            for (i, b) in buttons.enumerated() {
                guard let (page, code) = Self.tvButtons[b] else { throw ToolError("Device Hub has no mapping for \(b).") }
                let before = checked.contains(b) ? tvThumbnail(d) : nil
                for _ in 0..<(action == "double" ? 2 : 1) {
                    try withLink(d) { try CoreDeviceRequests.pressButton(deviceIdentifier: d.identifier, usagePage: page, usageCode: code, hold: action == "hold" ? 1.0 : 0.06) }
                }
                if let before {
                    try await Task.sleep(nanoseconds: 800_000_000)
                    if let after = tvThumbnail(d), after.difference(to: before) < 0.01 {
                        notes.append("\(b) went through Device Hub, but the screen didn't change, so it most likely did nothing; pair the Apple TV for the Remote protocol (appletv_pair_start) for menu and home.")
                    }
                }
                if i + 1 < buttons.count { try await Task.sleep(nanoseconds: UInt64(delay * 1e9)) }
            }
        } catch {
            throw ToolError("Couldn't press the Apple TV's buttons. \(why.isEmpty ? "" : why + " ")Device Hub: \(error)")
        }
        let said = "Pressed \(buttons.joined(separator: ", ")) on \(d.name) through Device Hub\(why.isEmpty ? "" : " (\(why))")."
        let res = ToolResult(content: [.text(([said] + notes).joined(separator: "\n"))], isError: notes.count == buttons.count)
        return try await afterRemote(res, d, args)
    }

    /// A small copy of the Apple TV's screen through Device Hub, for telling whether a press did anything.
    func tvThumbnail(_ d: DeviceInfo) -> Thumbnail? {
        guard let data = try? devicectl.screenshot(device: d), let img = try? ImageCodec.decode(data) else { return nil }
        return Thumbnail(img)
    }

    func afterRemote(_ r: ToolResult, _ d: DeviceInfo, _ args: Args) async throws -> ToolResult {
        guard (try args.bool("screenshot_after")) ?? false else { return r }
        try await Task.sleep(nanoseconds: 700_000_000)
        return await appendScreenshot(r, d)
    }

    func appendScreenshot(_ r: ToolResult, _ d: DeviceInfo) async -> ToolResult {
        var out = r
        do {
            out.content.append(contentsOf: try await screenshot(d, args: Args([:])).content)
        } catch {
            out.content.append(.text("No screenshot afterwards: \(error)"))
        }
        return out
    }

    // MARK: Fleet

    func routeReport(_ d: DeviceInfo) throws -> JSONValue {
        let p = d.devicePlatform
        if d.isSimulator {
            var routes: [String: JSONValue] = ["simctl": "Screenshots, recordings, apps, links and clipboard."]
            if p.hasTouchScreen || p == .tvOS {
                routes["webDriverAgent"] = .string("Touches, buttons, typing and the element tree through WebDriverAgent running in the simulator at \(simulatorWDA.absoluteString).")
            }
            return ["device": d.json, "platform": .string(p.rawValue), "simulator": true, "routes": .object(routes)]
        }
        var routes: [String: JSONValue] = [
            "deviceHub": .string(CoreDeviceRequests.frameworkAvailable
                ? (d.osMajor >= 27 ? "Xcode 27 CoreDevice present; \(p.rawValue) \(d.osVersion ?? "?") should offer input and picture once Developer Mode is on and Xcode 27's disk image is mounted (developer_disk_image mount: true)." : "Xcode 27 CoreDevice present; \(p.rawValue) \(d.osVersion ?? "?") is older than 27, so Device Hub input may be refused.")
                : "Xcode 27's CoreDevice framework isn't installed on this Mac."),
            "quickTimeCapture": .string(p == .watchOS ? "Apple Watch screens aren't offered to QuickTime." : "Try quicktime_capture action list; iPhone/iPad over USB, Apple TV over the network."),
        ]
        if p.hasTouchScreen { routes["webDriverAgent"] = "Fallback for touches and the element tree; see phone_setup." }
        if p == .tvOS { routes["webDriverAgent"] = "Optional: the tvOS runner (WebDriverAgentRunner-tvOS-unsigned.zip) gives ui_tree on the Apple TV." }
        if p == .tvOS { routes["remoteProtocol"] = .string(appleTV?.isInstalled == true ? "appletv_* tools (pair with appletv_pair_start)." : "Apple TV helper not installed.") }
        var o: [String: JSONValue] = ["device": d.json, "platform": .string(p.rawValue), "routes": .object(routes)]
        o["features"] = .array(d.capabilities.map { .string($0) })
        return .object(o)
    }

    func listDevices(_ args: Args) async throws -> ToolResult {
        var o: [String: JSONValue] = [:]
        do {
            let list = try router.devices(fresh: try args.bool("fresh") ?? false)
            o["devices"] = .array(list.map { d in
                var j = d.json.objectValue ?? [:]
                j["platform"] = .string(d.devicePlatform.rawValue)
                j["touchTools"] = .bool(d.devicePlatform.hasTouchScreen)
                j["featureCount"] = .int(d.capabilities.count)
                return .object(j)
            })
        } catch {
            o["devicesError"] = .string(String(describing: error))
        }
        if (try args.bool("include_capture")) ?? true {
            o["quickTimeScreens"] = .array(await USBScreenCapture.list(wait: 8).map { .object($0.mapValues { .string($0) }) })
        }
        if let appleTV {
            o["appleTVHelper"] = .string(appleTV.isInstalled ? "installed: appletv_discover finds Apple TVs on the network" : "not installed at \(appleTV.executable)")
        }
        return .text(JSONValue.object(o).jsonString(pretty: true))
    }

    func deviceDetails(_ args: Args) throws -> ToolResult {
        let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
        if d.isSimulator {
            return .text(JSONValue.object(["device": .string(d.name), "platform": .string(d.devicePlatform.rawValue), "simulator": true,
                                           "result": try requireSimctl().details(d.identifier), "routes": try routeReport(d)["routes"] ?? .null]).jsonString(pretty: true))
        }
        let kind = try args.string("kind") ?? "details"
        let kinds = subcommands(["device", "info"])
        if !kinds.isEmpty, !kinds.contains(kind) {
            throw ToolError("This Xcode's devicectl has no 'device info \(kind)'. It offers: \(kinds.joined(separator: ", ")).")
        }
        let extra = (args.raw["extra_args"]?.arrayValue ?? []).compactMap(\.stringValue)
        let r = try devicectl.runAny(["device", "info", kind, "--device", d.identifier] + extra, timeout: 120, json: true)
        if r.status != 0, r.json?["result"] == nil {
            throw ToolError("devicectl device info \(kind) failed: \((r.stderr.isEmpty ? r.stdout : r.stderr).prefix(800))")
        }
        var o: [String: JSONValue] = ["device": .string(d.name), "platform": .string(d.devicePlatform.rawValue), "result": r.json?["result"] ?? .null]
        if kind == "details" {
            o["features"] = .array(d.capabilities.map { .string($0) })
            o["routes"] = try routeReport(d)["routes"] ?? .null
        }
        return .text(Self.capped(JSONValue.object(o).jsonString(pretty: true), hint: kind == "apps" ? "Use list_apps with filter to find one app." : "Pass extra_args to narrow it, or use devicectl and filter the JSON."))
    }

    static func devicectlForFeature(_ id: String) -> (String, String?)? {
        let last = (id.split(separator: ".").last.map(String.init) ?? id).lowercased()
        let table: [String: (String, String?)] = [
            "getlockstate": ("devicectl device info lockState", "lockState"),
            "listprocesses": ("devicectl device info processes", "processes"),
            "listapps": ("devicectl device info apps", "apps"),
            "getdisplayinfo": ("devicectl device info displays", "displays"),
            "getdeviceinfo": ("devicectl device info details", "details"),
            "fetchddimetadata": ("devicectl device info ddiServices", "ddiServices"),
            "capturescreenshot": ("devicectl device capture screenshot (the screenshot tool)", nil),
            "launchapplication": ("devicectl device process launch (the open_app tool)", nil),
            "sendsignaltoprocess": ("devicectl device process terminate (the close_app tool)", nil),
            "openurl": ("devicectl device process openURL (the open_url tool)", nil),
        ]
        return table[last]
    }

    static let outputLimit = 40_000

    /// JSON that fits in limit characters: long lists are cut to their first items, with a note
    /// saying how many there were.
    static func shortened(_ j: JSONValue, limit: Int) -> (JSONValue, String?) {
        if j.jsonString().count <= limit { return (j, nil) }
        var cuts: [String] = []
        func cut(_ v: JSONValue, _ keep: Int, _ path: String) -> JSONValue {
            switch v {
            case .array(let a):
                if a.count > keep { cuts.append("\(path.isEmpty ? "the list" : path): first \(keep) of \(a.count)") }
                return .array(a.prefix(keep).map { cut($0, keep, path) })
            case .object(let o):
                var out: [String: JSONValue] = [:]
                for (k, x) in o { out[k] = cut(x, keep, path.isEmpty ? k : path + "." + k) }
                return .object(out)
            default: return v
            }
        }
        for keep in [200, 100, 50, 25, 10, 5, 2, 1] {
            cuts = []
            let v = cut(j, keep, "")
            if v.jsonString().count <= limit {
                return (v, "Cut to fit: \(Set(cuts).sorted().joined(separator: "; ")). Narrow the command (a filter or --include flags) for the rest.")
            }
        }
        return (.string(capped(j.jsonString(), limit: limit, hint: "")), "Too large even with lists cut; narrow the command.")
    }
    static func capped(_ text: String, limit: Int = outputLimit, hint: String) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n… cut at \(limit) of \(text.count) characters. \(hint)"
    }

    static func needsDevice(_ args: [String]) -> Bool {
        guard let first = args.first else { return false }
        if args.contains("--device") || args.contains("-d") { return false }
        if first == "device" { return true }
        if first == "manage" { return args.count > 1 && ["pair", "unpair", "ddis"].contains(args[1]) == true && args.dropFirst(1).first != "ddis" }
        return false
    }

    func runDevicectl(_ args: Args) throws -> ToolResult {
        var argv = (args.raw["args"]?.arrayValue ?? []).compactMap(\.stringValue)
        guard !argv.isEmpty else { throw ToolError("args must list the devicectl command.") }
        if argv.first == "xcrun" { argv.removeFirst() }
        if argv.first == "devicectl" { argv.removeFirst() }
        var deviceName: String?
        if Self.needsDevice(argv) {
            let d = try router.resolve(try args.string("device") ?? baseConfig.defaultDevice)
            deviceName = d.name
            // devicectl takes --device after the subcommand words, before the positional arguments.
            let words = argv.prefix { !$0.hasPrefix("-") }
            var insertAt = min(words.count, 3)
            if argv.first == "manage" { insertAt = min(words.count, 2) }
            argv.insert(contentsOf: ["--device", d.identifier], at: insertAt)
        }
        let timeout = min(max(try args.double("timeout") ?? 120, 1), 900)
        let r = try devicectl.runAny(argv, timeout: timeout, input: try args.string("stdin").map { Data($0.utf8) }, json: try args.bool("json") ?? true)
        var o: [String: JSONValue] = ["command": .string((["devicectl"] + argv).joined(separator: " ")), "exitStatus": .int(Int(r.status))]
        if let deviceName { o["device"] = .string(deviceName) }
        if let j = r.json {
            let (kept, note) = Self.shortened(j, limit: Self.outputLimit)
            o["json"] = kept
            if let note { o["json_note"] = .string(note) }
        }
        let so = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let se = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !so.isEmpty, r.json == nil { o["stdout"] = .string(Self.capped(so, limit: 20000, hint: "Narrow the command.")) }
        if !se.isEmpty { o["stderr"] = .string(String(se.suffix(8000))) }
        return ToolResult(content: [.text(JSONValue.object(o).jsonString(pretty: true))], isError: r.status != 0)
    }

    func devicectlHelp(_ args: Args) throws -> ToolResult {
        let path = (args.raw["args"]?.arrayValue ?? []).compactMap(\.stringValue)
        let r = try devicectl.runAny(path + ["--help"], timeout: 30, json: false)
        let text = (r.stdout + (r.stderr.isEmpty ? "" : "\n" + r.stderr)).trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolResult(content: [.text(text.isEmpty ? "devicectl printed nothing." : String(text.prefix(30000)))], isError: r.status != 0 && text.isEmpty)
    }
}
