import CoreGraphics
import Foundation
import MCPKit

public struct ServerConfig {
    /// auto: Device Hub's CoreDevice input service when available, else WebDriverAgent.
    public enum Backend: String { case auto, coredevice, wda }

    public var backend: Backend = .auto
    /// WebDriverAgent address. When nil it is found through Xcode's device tunnel.
    public var wdaURL: URL?
    public var wdaBundleId: String?
    public var defaultDevice: String?
    public var defaultScale: Double = 2
    public var maxDimension: Double = 1568

    public init() {}

    public static func parseBackend(_ s: String) -> Backend? {
        switch s.lowercased() {
        case "auto": return .auto
        case "coredevice", "devicehub", "device-hub", "hid": return .coredevice
        case "wda", "webdriveragent", "xctest": return .wda
        default: return nil
        }
    }

    public static func parseURL(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("http://") || t.hasPrefix("https://") else { return nil }
        return URL(string: t.hasSuffix("/") ? t : t + "/")
    }

    /// Reads IPHONE_MCP_* environment variables.
    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ServerConfig {
        var c = ServerConfig()
        if let b = env["IPHONE_MCP_BACKEND"].flatMap(parseBackend) { c.backend = b }
        if let u = env["IPHONE_MCP_WDA_URL"].flatMap(parseURL) { c.wdaURL = u }
        if let b = env["IPHONE_MCP_WDA_BUNDLE_ID"], !b.isEmpty { c.wdaBundleId = b }
        if let d = env["IPHONE_MCP_DEVICE"], !d.isEmpty { c.defaultDevice = d }
        if let s = env["IPHONE_MCP_SCALE"], let v = Double(s), v > 0 { c.defaultScale = min(v, 3) }
        if let m = env["IPHONE_MCP_MAX_DIMENSION"], let v = Double(m), v >= 0 { c.maxDimension = v }
        return c
    }
}

/// The MCP tools for seeing and controlling an iPhone.
public final class IPhoneTools: ToolProvider {
    public let config: ServerConfig
    public let driver: PhoneDriver
    public let devicectl: Devicectl

    /// Size of the last screenshot returned to the agent. Tap coordinates are read in this space.
    private(set) var space: Size?
    /// Thumbnail of the last screen the agent saw, for iphone_wait_for's "changes" condition.
    private(set) var lastThumbnail: Thumbnail?

    /// Ends Device Hub control of the phone (the picture stream that shows the remote-control
    /// banner), for example before its camera is used through Continuity Camera.
    public func releaseControl() {
        if let smart = driver as? SmartDriver { smart.coreDevice?.releaseStream() }
        if let cd = driver as? CoreDeviceDriver { cd.releaseStream() }
    }

    /// Locks the phone through Device Hub and says what was checked, or nil without Device Hub.
    public func lockPhone() async -> String? {
        guard let cd = (try? await control(ButtonControl.self)) as? CoreDeviceDriver else { return nil }
        do { return try await cd.lock(true) } catch { return "Couldn't lock the phone: \(error)" }
    }

    public init(config: ServerConfig, driver: PhoneDriver? = nil, devicectl: Devicectl = Devicectl()) {
        self.config = config
        self.devicectl = devicectl
        if let driver {
            self.driver = driver
            return
        }
        let locator = WDALocator(devicectl: devicectl, device: config.defaultDevice, bundleId: config.wdaBundleId)
        let wda = config.backend == .coredevice ? nil : NativeDriver(locator: locator, explicitURL: config.wdaURL)
        let coreDevice = config.backend == .wda ? nil : CoreDeviceDriver(devicectl: devicectl, device: config.defaultDevice)
        self.driver = SmartDriver(coreDevice: coreDevice, wda: wda, devicectl: devicectl, device: config.defaultDevice)
    }

    /// Runs the self-check and formats the result as JSON.
    public func selfCheckReport() async throws -> String {
        let cd = (driver as? SmartDriver)?.coreDevice ?? (driver as? CoreDeviceDriver)
        let (steps, verdict) = await SelfCheck(devicectl: devicectl, device: config.defaultDevice, coreDevice: cd).run()
        let routes = await PhoneSetup(devicectl: devicectl).run(device: config.defaultDevice, options: PhoneSetup.Options())
        return JSONValue.object([
            "oneCableSharing": .string(verdict),
            "steps": .array(steps.map(\.json)),
            "routes": routes,
        ]).jsonString(pretty: true)
    }

    /// The driver actually in use (resolving the automatic choice).
    func activeDriver() async throws -> PhoneDriver {
        if let s = driver as? SmartDriver {
            let chosen = try await s.resolve()
            if let n = chosen as? NativeDriver { return try await n.resolve() }
            return chosen
        }
        if let n = driver as? NativeDriver { return try await n.resolve() }
        return driver
    }

    public static let instructions = """
    Controls the user's iPhone natively through Apple's developer services: Device Hub's CoreDevice \
    input service, or XCTest UI automation (WebDriverAgent). Start with iphone_screenshot, \
    iphone_read_screen (text on screen with tap coordinates) or iphone_ui_tree (labeled elements, \
    when WebDriverAgent is available). All x/y coordinates are pixels in the most recent screenshot, \
    origin at the top-left. Prefer iphone_tap_element for buttons and labels, iphone_open_app and \
    iphone_close_app for apps, iphone_alert for system alerts, and iphone_home to get back to the Home \
    Screen. Action tools accept screenshot_after: true to return the new screen in the same call; use \
    iphone_wait_for to wait for text to appear or the screen to change. Scrolling 'down' shows content \
    further down the page.
    """

    // MARK: Schemas

    public static func schema(_ props: [String: JSONValue], required: [String] = []) -> JSONValue {
        ["type": "object", "properties": .object(props), "required": .array(required.map { .string($0) }), "additionalProperties": false]
    }

    static func num(_ d: String) -> JSONValue { ["type": "number", "description": .string(d)] }
    static func str(_ d: String) -> JSONValue { ["type": "string", "description": .string(d)] }
    static func boolean(_ d: String) -> JSONValue { ["type": "boolean", "description": .string(d)] }

    public var tools: [ToolDefinition] { Self.all }

    /// Tools that change the screen; they take an optional screenshot_after flag.
    static let actionTools: Set<String> = [
        "iphone_tap", "iphone_tap_text", "iphone_double_tap", "iphone_long_press", "iphone_swipe", "iphone_scroll",
        "iphone_type_text", "iphone_press_key", "iphone_home", "iphone_app_switcher", "iphone_spotlight",
        "iphone_control_center", "iphone_open_app", "iphone_close_app", "iphone_tap_element",
        "iphone_press_button", "iphone_alert", "iphone_lock", "iphone_open_url",
    ]

    public static let all: [ToolDefinition] = base.map { def in
        guard actionTools.contains(def.name), case .object(var schema) = def.inputSchema,
              case .object(var props) = schema["properties"] ?? .object([:]) else { return def }
        if props["screenshot_after"] == nil {
            props["screenshot_after"] = boolean("Return a screenshot of the result in the same call. Default false, except where noted.")
        }
        schema["properties"] = .object(props)
        var d = def
        d.inputSchema = .object(schema)
        return d
    }

    static let base: [ToolDefinition] = [
        ToolDefinition(name: "iphone_status", title: "iPhone status",
                       description: "Shows whether the iPhone can be seen and controlled: the WebDriverAgent connection, the iOS version and paired devices.",
                       inputSchema: schema([:]), readOnly: true),
        ToolDefinition(name: "iphone_screenshot", title: "Screenshot",
                       description: "Takes a screenshot of the iPhone screen. Coordinates for taps and swipes are pixels in this image (top-left origin) until the next screenshot.",
                       inputSchema: schema([
                           "scale": num("Pixels per phone point, 0.5 to 3. Default 2."),
                           "format": ["type": "string", "enum": ["png", "jpeg"], "description": "Image format. Default png."],
                           "max_dimension": num("Longest side in pixels; the image is shrunk to fit. Default 1568. 0 means no limit."),
                       ]), readOnly: true),
        ToolDefinition(name: "iphone_read_screen", title: "Read screen text",
                       description: "Reads all text on the iPhone screen with on-device OCR. Returns each piece of text with x/y tap coordinates in screenshot space. Also sets the coordinate space like a screenshot does.",
                       inputSchema: schema([
                           "fast": boolean("Faster, less accurate recognition. Default false."),
                           "include_screenshot": boolean("Also return the screenshot image. Default false."),
                       ]), readOnly: true),
        ToolDefinition(name: "iphone_tap", title: "Tap",
                       description: "Taps the iPhone screen at x, y (pixels in the latest screenshot).",
                       inputSchema: schema(["x": num("X in screenshot pixels."), "y": num("Y in screenshot pixels.")], required: ["x", "y"])),
        ToolDefinition(name: "iphone_tap_text", title: "Tap text",
                       description: "Finds text on screen with OCR and taps it. Exact matches win over partial ones.",
                       inputSchema: schema([
                           "text": str("The text to tap, for example a button label."),
                           "index": ["type": "integer", "description": "Which match to tap when several match, 0-based in reading order. Default 0."],
                       ], required: ["text"])),
        ToolDefinition(name: "iphone_double_tap", title: "Double tap",
                       description: "Double-taps at x, y (pixels in the latest screenshot).",
                       inputSchema: schema(["x": num("X in screenshot pixels."), "y": num("Y in screenshot pixels.")], required: ["x", "y"])),
        ToolDefinition(name: "iphone_long_press", title: "Long press",
                       description: "Touches and holds at x, y, for context menus or rearranging icons.",
                       inputSchema: schema([
                           "x": num("X in screenshot pixels."), "y": num("Y in screenshot pixels."),
                           "duration": num("Seconds to hold. Default 1.0."),
                       ], required: ["x", "y"])),
        ToolDefinition(name: "iphone_swipe", title: "Swipe",
                       description: "Drags a finger from one point to another (pixels in the latest screenshot).",
                       inputSchema: schema([
                           "from_x": num("Start X."), "from_y": num("Start Y."), "to_x": num("End X."), "to_y": num("End Y."),
                           "duration": num("Seconds the drag takes. Default 0.3; slower drags scroll less."),
                           "hold": num("Seconds to hold before moving, to pick up an item. Default 0."),
                       ], required: ["from_x", "from_y", "to_x", "to_y"])),
        ToolDefinition(name: "iphone_scroll", title: "Scroll",
                       description: "Scrolls content. 'down' shows what is further down, like flicking a finger up.",
                       inputSchema: schema([
                           "direction": ["type": "string", "enum": ["up", "down", "left", "right"], "description": "Which way to scroll."],
                           "amount": num("Distance in screenshot pixels. Default half the screen."),
                           "x": num("Where to scroll, X. Default screen center."),
                           "y": num("Where to scroll, Y. Default screen center."),
                       ], required: ["direction"])),
        ToolDefinition(name: "iphone_type_text", title: "Type text",
                       description: "Types text into the focused field on the iPhone. Tap the field first. Newlines press Return. Characters a US keyboard can't type (accents, emoji) go through the phone's clipboard, which replaces what was on it, and iOS may ask to allow pasting. With Smart Punctuation on, iOS turns straight quotes and dashes into curly quotes and long dashes as they are typed.",
                       inputSchema: schema([
                           "text": str("Text to type."),
                           "allow_paste": boolean("If iOS asks whether to allow pasting, tap Allow Paste. Default false: the question is reported instead."),
                           "submit": boolean("Press Return after typing. Default false."),
                       ], required: ["text"])),
        ToolDefinition(name: "iphone_press_key", title: "Press key",
                       description: "Presses a key: a single character (a letter, digit or symbol, so cmd+w, cmd+a or cmd+c work with modifiers) or return, tab, space, delete, forward_delete, escape, up, down, left, right, home, end, page_up, page_down, optionally with modifiers.",
                       inputSchema: schema([
                           "key": str("Key name."),
                           "modifiers": ["type": "array", "items": ["type": "string", "enum": ["cmd", "shift", "option", "control"]], "description": "Modifier keys to hold."],
                       ], required: ["key"])),
        ToolDefinition(name: "iphone_home", title: "Go to Home Screen",
                       description: "Goes to the iPhone Home Screen.", inputSchema: schema([:])),
        ToolDefinition(name: "iphone_app_switcher", title: "Open App Switcher",
                       description: "Opens the App Switcher.", inputSchema: schema([:])),
        ToolDefinition(name: "iphone_spotlight", title: "Open Spotlight",
                       description: "Opens Spotlight search on the iPhone.", inputSchema: schema([:])),
        ToolDefinition(name: "iphone_control_center", title: "Open Control Center",
                       description: "Opens Control Center.", inputSchema: schema([:])),
        ToolDefinition(name: "iphone_open_app", title: "Open app",
                       description: "Opens an app by name (through Spotlight) or by bundle id (through Xcode's devicectl, or WebDriverAgent).",
                       inputSchema: schema([
                           "name": str("App name as shown on the Home Screen, for example Settings."),
                           "bundle_id": str("Bundle identifier, for example com.apple.Preferences. Needs Xcode or WebDriverAgent."),
                           "device": str("Device name or identifier for devicectl. Default: the only paired iPhone."),
                       ])),
        ToolDefinition(name: "iphone_list_apps", title: "List apps",
                       description: "Lists apps installed on the iPhone with their bundle ids. Needs Xcode (devicectl) and the phone paired with this Mac.",
                       inputSchema: schema([
                           "filter": str("Only apps whose name or bundle id contains this."),
                           "device": str("Device name or identifier. Default: the only paired iPhone."),
                       ]), readOnly: true),
        ToolDefinition(name: "iphone_open_url", title: "Open link",
                       description: "Opens a web link or an app's deep link (for example myapp://path) on the iPhone, bringing the app that handles it to the front. Needs Xcode 27.",
                       inputSchema: schema([
                           "url": str("The URL to open."),
                           "device": str("Device name or identifier. Default: the only paired iPhone."),
                       ], required: ["url"])),
        ToolDefinition(name: "iphone_clipboard", title: "Clipboard",
                       description: "Reads the iPhone's clipboard text, or replaces it when text is given. Needs Xcode 27.",
                       inputSchema: schema([
                           "text": str("Text to put on the iPhone's clipboard. Leave out to read the clipboard."),
                           "device": str("Device name or identifier. Default: the only paired iPhone."),
                       ])),
        ToolDefinition(name: "iphone_setup", title: "Set up the iPhone",
                       description: "Reports which routes the iPhone offers (Device Hub input and picture, the experimental remote automation service for iOS 17 to 26, Developer Mode, AssistiveTouch) and can prepare it: pair with this Mac, mount Xcode's developer disk image, show the Developer Mode switch in Settings, or turn AssistiveTouch on or off. Only does what the arguments ask; with none it only reports.",
                       inputSchema: schema([
                           "pair": boolean("Pair this Mac with the phone; the phone asks to Trust it. Default false."),
                           "mount_disk_image": boolean("Mount or update Xcode's developer disk image on the phone, as Xcode does. Default false."),
                           "reveal_developer_mode": boolean("Show the Developer Mode switch in the phone's Settings (turning it on is done on the phone). Default false."),
                           "assistive_touch": boolean("Turn AssistiveTouch on (true) or off (false) over USB. Leave out to keep it as is."),
                           "device": str("Device name or identifier. Default: the only paired iPhone."),
                       ])),
        ToolDefinition(name: "iphone_list_devices", title: "List devices",
                       description: "Lists iPhones and other devices paired with this Mac in Xcode (devicectl).",
                       inputSchema: schema([:]), readOnly: true),
        ToolDefinition(name: "iphone_ui_tree", title: "On-screen elements",
                       description: "Lists the elements on screen as XCTest sees them (buttons, text, fields, cells) with labels and tap coordinates in screenshot pixels. Without WebDriverAgent on iOS 17 or later, the accessibility service lists them instead, in the order VoiceOver reads them, with labels and roles but no positions.",
                       inputSchema: schema([
                           "filter": str("Only elements whose label, id or value contains this."),
                           "all": boolean("Include unlabeled containers too. Default false."),
                       ]), readOnly: true),
        ToolDefinition(name: "iphone_tap_element", title: "Tap element",
                       description: "Taps the on-screen element whose label, accessibility id or value matches the text (exact matches first). Without WebDriverAgent it activates the first element whose label contains the text through the accessibility service, as VoiceOver's double tap does. iphone_tap_text uses OCR on the screenshot instead.",
                       inputSchema: schema([
                           "text": str("Label, accessibility id or value of the element."),
                           "type": str("Only this element type, for example Button, Cell, TextField, Switch."),
                           "index": ["type": "integer", "description": "Which match when several match, 0-based. Default 0."],
                       ], required: ["text"])),
        ToolDefinition(name: "iphone_alert", title: "System alert",
                       description: "Reads or answers the alert on screen (permission prompts and the like).",
                       inputSchema: schema([
                           "action": ["type": "string", "enum": ["read", "accept", "dismiss"], "description": "read (default), accept or dismiss."],
                           "button": str("Press this button by name instead of the default accept or dismiss button."),
                       ])),
        ToolDefinition(name: "iphone_press_button", title: "Press hardware button",
                       description: "Presses a hardware button: home, volume_up or volume_down.",
                       inputSchema: schema(["button": ["type": "string", "enum": ["home", "volume_up", "volume_down"], "description": "Which button."]], required: ["button"])),
        ToolDefinition(name: "iphone_lock", title: "Lock or wake",
                       description: "Locks the iPhone, or wakes it to the Lock Screen with locked: false (a passcode still has to be entered on the phone).",
                       inputSchema: schema(["locked": boolean("true locks (default), false wakes.")])),
        ToolDefinition(name: "iphone_close_app", title: "Quit app",
                       description: "Quits an app by bundle id or name.",
                       inputSchema: schema([
                           "bundle_id": str("Bundle identifier, for example com.apple.Preferences."),
                           "name": str("App name, looked up with Xcode's devicectl."),
                           "device": str("Device name or identifier. Default: the only paired iPhone."),
                       ])),
        ToolDefinition(name: "iphone_active_app", title: "Frontmost app",
                       description: "Shows which app is in front, with its bundle id. Without WebDriverAgent it reads the developer services' process list instead.",
                       inputSchema: schema([:]), readOnly: true),
        ToolDefinition(name: "iphone_wait_for", title: "Wait for the screen",
                       description: "Waits until text appears or disappears on screen, the screen changes from the last screenshot, or the screen stops changing. Returns a screenshot when done.",
                       inputSchema: schema([
                           "text": str("Text to wait for (OCR, ignoring case)."),
                           "gone": boolean("Wait for the text to disappear instead. Default false."),
                           "until": ["type": "string", "enum": ["text", "changes", "settles"],
                                     "description": "text (default when text is given), changes (anything differs from the last screenshot), or settles (stops changing)."],
                           "timeout": num("Seconds to wait at most, up to 60. Default 10."),
                       ]), readOnly: true),
        ToolDefinition(name: "iphone_self_check", title: "Self-check",
                       description: "Checks every route to the phone and whether QuickTime-style USB capture and the iOS 27 developer connection can be used together over one cable. Sends no touches; the phone briefly shows that the Mac is controlling it. Takes about 15 seconds.",
                       inputSchema: schema([:]), readOnly: true),
        ToolDefinition(name: "iphone_wait", title: "Wait",
                       description: "Waits a number of seconds (at most 30) for the screen to settle.",
                       inputSchema: schema(["seconds": num("Seconds to wait.")], required: ["seconds"]), readOnly: true),
    ]

    // MARK: Dispatch

    public func call(name: String, arguments: [String: JSONValue]) async -> ToolResult {
        let args = Args(arguments)
        var result = await run(name: name, args: args)
        let wantShot = ((try? args.bool("screenshot_after")) ?? nil) ?? false
        if !result.isError, Self.actionTools.contains(name), wantShot {
            do {
                let launching = ["iphone_open_app", "iphone_open_url", "iphone_spotlight"].contains(name)
                try await settle(limit: launching ? 6 : 2)
                let shot = try await screenshot(Args([:]))
                result.content.append(contentsOf: shot.content)
            } catch {
                result.content.append(.text("(No screenshot afterwards: \(error))"))
            }
        }
        return result
    }

    func run(name: String, args: Args) async -> ToolResult {
        do {
            switch name {
            case "iphone_status": return try await status()
            case "iphone_screenshot": return try await screenshot(args)
            case "iphone_read_screen": return try await readScreen(args)
            case "iphone_tap": return try await tap(args, count: 1)
            case "iphone_double_tap": return try await tap(args, count: 2)
            case "iphone_tap_text": return try await tapText(args)
            case "iphone_long_press": return try await longPress(args)
            case "iphone_swipe": return try await swipe(args)
            case "iphone_scroll": return try await scroll(args)
            case "iphone_type_text": return try await typeText(args)
            case "iphone_press_key": return try await pressKey(args)
            case "iphone_home": return try await goHomeChecked()
            case "iphone_app_switcher":
                return try await expectChange("the App Switcher", done: "Opened the App Switcher.") { try await self.driver.appSwitcher() }
            case "iphone_spotlight":
                return try await expectChange("Spotlight", done: "Opened Spotlight. Type with type_text.") { try await self.driver.spotlight() }
            case "iphone_control_center":
                return try await expectChange("Control Center", done: "Opened Control Center.") { try await self.driver.controlCenter() }
            case "iphone_open_app": return try await openApp(args)
            case "iphone_list_apps": return try await listApps(args)
            case "iphone_list_devices": return try await listDevices()
            case "iphone_setup":
                var o = PhoneSetup.Options()
                o.pair = try args.bool("pair") ?? false
                o.mountDiskImage = try args.bool("mount_disk_image") ?? false
                o.revealDeveloperMode = try args.bool("reveal_developer_mode") ?? false
                o.assistiveTouch = try args.bool("assistive_touch")
                let report = await PhoneSetup(devicectl: devicectl).run(device: try args.string("device") ?? config.defaultDevice, options: o)
                return .text(report.jsonString(pretty: true))
            case "iphone_open_url":
                let url = try args.requireString("url")
                guard let u = URL(string: url), let scheme = u.scheme, !scheme.isEmpty else {
                    throw ToolError("\(url) isn't a URL; include the scheme, like https:// or myapp://.")
                }
                let d = try devicectl.resolve(try args.string("device") ?? config.defaultDevice)
                try devicectl.openURL(url, device: d)
                return .text("Opened \(url) on \(d.name).")
            case "iphone_clipboard":
                let d = try devicectl.resolve(try args.string("device") ?? config.defaultDevice)
                if let text = try args.string("text") {
                    try devicectl.copyToPasteboard(text, device: d)
                    return .text("Put \(text.count) characters on \(d.name)'s clipboard.")
                }
                let text = try devicectl.pasteboardText(device: d)
                return .text(JSONValue.object(["device": .string(d.name), "text": .string(text)]).jsonString())
            case "iphone_wait_for": return try await waitFor(args)
            case "iphone_ui_tree": return try await uiTree(args)
            case "iphone_tap_element": return try await tapElement(args)
            case "iphone_alert": return try await alert(args)
            case "iphone_press_button":
                let name = try args.requireString("button")
                guard let b = HardwareButton.parse(name) else { throw ToolError("button must be home, volume_up or volume_down.") }
                try await control(ButtonControl.self).pressButton(b)
                return .text("Pressed \(b.rawValue).")
            case "iphone_lock":
                let locked = try args.bool("locked") ?? true
                let c = try await control(ButtonControl.self)
                if let cd = c as? CoreDeviceDriver { return .text(try await cd.lock(locked)) }
                try await c.setLocked(locked)
                return .text(locked ? "Locked the iPhone." : "Woke the iPhone.")
            case "iphone_close_app": return try await closeApp(args)
            case "iphone_active_app":
                return .text(JSONValue.object(try await control(AppControl.self).activeApp()).jsonString())
            case "iphone_self_check":
                return .text(try await selfCheckReport())
            case "iphone_wait":
                let s = min(max(try args.requireDouble("seconds"), 0), 30)
                try await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
                return .text("Waited \(s) s.")
            default:
                return .error("Unknown tool \(name).")
            }
        } catch let e as ToolError {
            return .error(e.message)
        } catch {
            return .error(String(describing: error))
        }
    }

    func settle(limit: Double) async throws {
        try await Task.sleep(nanoseconds: 500_000_000)
        let deadline = Date().addingTimeInterval(limit)
        var last: Thumbnail?
        while Date() < deadline {
            guard let t = Thumbnail(try await driver.capture().image) else { return }
            if let last, !t.isMostlyBlack, t.difference(to: last) < 0.01 { return }
            last = t
            try await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    // MARK: Seeing

    struct Rendered {
        let data: Data
        let format: ImageFormat
        let width: Int
        let height: Int
    }

    func render(_ capture: Capture, scale: Double, maxDimension: Double, format: ImageFormat) throws -> Rendered {
        let (w, h) = ImageSizing.outputSize(points: capture.size, scale: scale, maxDimension: maxDimension)
        guard let resized = ImageCodec.resize(capture.image, width: w, height: h) else {
            throw ToolError("Couldn't resize the screenshot.")
        }
        let data = try ImageCodec.encode(resized, format: format)
        space = Size(width: Double(w), height: Double(h))
        lastThumbnail = Thumbnail(capture.image)
        return Rendered(data: data, format: format, width: w, height: h)
    }

    func screenshot(_ args: Args) async throws -> ToolResult {
        let scale = min(max(try args.double("scale") ?? config.defaultScale, 0.5), 3)
        let maxDim = try args.double("max_dimension") ?? config.maxDimension
        let format = ImageFormat(rawValue: (try args.string("format") ?? "png").lowercased()) ?? .png
        let capture = try await driver.capture()
        let r = try render(capture, scale: scale, maxDimension: maxDim, format: format)
        return ToolResult(content: [
            .image(data: r.data, mimeType: r.format.mimeType),
            .text("Screenshot is \(r.width)×\(r.height) px. Use these pixel coordinates for taps and swipes."),
        ])
    }

    func readScreen(_ args: Args) async throws -> ToolResult {
        let capture = try await driver.capture()
        let r = try render(capture, scale: config.defaultScale, maxDimension: config.maxDimension,
                           format: (try args.bool("include_screenshot") ?? false) ? .png : .jpeg)
        let items = try TextRecognizer.recognize(capture.image, space: Size(width: Double(r.width), height: Double(r.height)),
                                                 fast: try args.bool("fast") ?? false)
        let body: JSONValue = [
            "width": .int(r.width), "height": .int(r.height),
            "items": .array(items.map(\.json)),
        ]
        var content: [ToolContent] = []
        if try args.bool("include_screenshot") ?? false {
            content.append(.image(data: r.data, mimeType: r.format.mimeType))
        }
        let summary = items.isEmpty ? "No text found on screen." : "Found \(items.count) pieces of text. x/y are tap coordinates in a \(r.width)×\(r.height) screenshot."
        content.append(.text(summary + "\n" + body.jsonString()))
        return ToolResult(content: content)
    }

    // MARK: Coordinates

    /// The space tap coordinates are read in; if nothing was captured yet, capture once to learn it.
    func currentSpace() async throws -> Size {
        if let space { return space }
        let capture = try await driver.capture()
        let (w, h) = ImageSizing.outputSize(points: capture.size, scale: config.defaultScale, maxDimension: config.maxDimension)
        let s = Size(width: Double(w), height: Double(h))
        space = s
        return s
    }

    func normalized(_ x: Double, _ y: Double) async throws -> Point {
        let s = try await currentSpace()
        return try CoordinateMapper.map(Point(x: x, y: y), from: s, into: Box(x: 0, y: 0, width: 1, height: 1))
    }

    static func fmt(_ v: Double) -> String { String(Int(v.rounded())) }

    // MARK: Touch

    func tap(_ args: Args, count: Int) async throws -> ToolResult {
        let x = try args.requireDouble("x"), y = try args.requireDouble("y")
        try await driver.tap(at: normalized(x, y), count: count)
        return .text("\(count == 2 ? "Double-tapped" : "Tapped") at (\(Self.fmt(x)), \(Self.fmt(y))).")
    }

    func tapText(_ args: Args) async throws -> ToolResult {
        let query = try args.requireString("text")
        let index = max(0, try args.int("index") ?? 0)
        let capture = try await driver.capture()
        let (w, h) = ImageSizing.outputSize(points: capture.size, scale: config.defaultScale, maxDimension: config.maxDimension)
        let s = Size(width: Double(w), height: Double(h))
        let items = try TextRecognizer.recognize(capture.image, space: s)
        space = s
        guard let hit = TextRecognizer.match(query, in: items, index: index) else {
            let seen = items.prefix(40).map(\.text).joined(separator: " | ")
            return .error("Couldn't find '\(query)' on screen. Text on screen: \(seen.isEmpty ? "none" : seen)")
        }
        let p = try CoordinateMapper.map(Point(x: hit.box.midX, y: hit.box.midY), from: s, into: Box(x: 0, y: 0, width: 1, height: 1))
        try await driver.tap(at: p, count: 1)
        return .text("Tapped '\(hit.text)' at (\(Self.fmt(hit.box.midX)), \(Self.fmt(hit.box.midY))) in a \(w)×\(h) screenshot.")
    }

    func longPress(_ args: Args) async throws -> ToolResult {
        let x = try args.requireDouble("x"), y = try args.requireDouble("y")
        let d = min(max(try args.double("duration") ?? 1.0, 0.1), 10)
        try await driver.longPress(at: normalized(x, y), duration: d)
        return .text("Pressed and held at (\(Self.fmt(x)), \(Self.fmt(y))) for \(d) s.")
    }

    func swipe(_ args: Args) async throws -> ToolResult {
        let fx = try args.requireDouble("from_x"), fy = try args.requireDouble("from_y")
        let tx = try args.requireDouble("to_x"), ty = try args.requireDouble("to_y")
        let d = min(max(try args.double("duration") ?? 0.3, 0.05), 5)
        let hold = min(max(try args.double("hold") ?? 0, 0), 5)
        let a = try await normalized(fx, fy)
        let b = try await normalized(tx, ty)
        try await driver.drag(from: a, to: b, duration: d, hold: hold)
        return .text("Swiped from (\(Self.fmt(fx)), \(Self.fmt(fy))) to (\(Self.fmt(tx)), \(Self.fmt(ty))).")
    }

    func scroll(_ args: Args) async throws -> ToolResult {
        let dirName = try args.requireString("direction").lowercased()
        guard let dir = ScrollDirection(rawValue: dirName) else {
            throw ToolError("direction must be up, down, left or right.")
        }
        let s = try await currentSpace()
        let horizontal = (dir == .left || dir == .right)
        let limit = horizontal ? s.width : s.height
        let amount = try args.double("amount") ?? limit * 0.5
        let center = Point(x: try args.double("x") ?? s.width / 2, y: try args.double("y") ?? s.height / 2)
        let total = min(max(amount, 10), limit * 5)
        let chunk = limit * 0.4
        let slop = s.width * 0.03
        let sign: Double = (dir == .down || dir == .right) ? 1 : -1
        let mid = Point(x: min(max(center.x, s.width * 0.2), s.width * 0.8), y: min(max(center.y, s.height * 0.3), s.height * 0.7))
        func clamp(_ p: Point) -> Point { Point(x: min(max(p.x, 1), s.width - 1), y: min(max(p.y, 1), s.height - 1)) }
        func meter() async -> ScrollMeter? { (try? await driver.capture()).flatMap { ScrollMeter($0.image) } }

        var before = await meter()
        var moved = 0.0, drags = 0, estimated = false, stalled = false
        while drags < 10, total - moved > max(6, total * 0.08) {
            let each = min(chunk, total - moved + slop)
            let (from, to) = dir.drag(center: mid, distance: each)
            let a = try CoordinateMapper.map(clamp(from), from: s, into: Box(x: 0, y: 0, width: 1, height: 1))
            let b = try CoordinateMapper.map(clamp(to), from: s, into: Box(x: 0, y: 0, width: 1, height: 1))
            try await driver.scrollDrag(from: a, to: b)
            drags += 1
            let after = await meter()
            guard let prev = before, let now = after, let f = now.shift(from: prev, horizontal: horizontal) else {
                moved += max(0, each - slop)
                estimated = true
                before = after
                continue
            }
            before = now
            let px = f * limit * sign
            if px < max(3, each * 0.1) {
                stalled = true
                break
            }
            moved += px
        }
        let asked = Self.fmt(total)
        if moved < 3 && stalled {
            return .text("Nothing moved when scrolling \(dir.rawValue): this part of the screen may not scroll, or the list is already at its end.")
        }
        var said = "Scrolled \(dir.rawValue) by about \(Self.fmt(moved)) px of the \(asked) asked\(drags > 1 ? ", in \(drags) drags" : "")."
        if stalled { said += " It stopped moving, so the list most likely reached its end." }
        if estimated { said += " Part of the distance is estimated, since the screenshots didn't show how far the content moved." }
        return .text(said)
    }

    func thumbNow() async -> Thumbnail? { (try? await driver.capture()).flatMap { Thumbnail($0.image) } }

    /// Runs an action that should change the screen, tries it once more if the screen stayed the
    /// same, and says so if it still didn't change.
    func expectChange(_ what: String, done: String, _ action: () async throws -> Void) async throws -> ToolResult {
        let before = await thumbNow()
        try await action()
        guard let before else { return .text(done + " (I couldn't take a screenshot to check.)") }
        try await Task.sleep(nanoseconds: 400_000_000)
        if let after = await thumbNow(), after.difference(to: before) >= 0.03 { return .text(done) }
        try await action()
        try await Task.sleep(nanoseconds: 400_000_000)
        if let after = await thumbNow(), after.difference(to: before) >= 0.03 { return .text(done + " It took a second try.") }
        return .error("The screen didn't change after two tries, so \(what) most likely didn't open. Take a screenshot to see what's in front; a prompt or sheet may be in the way.")
    }

    /// Presses Home until a further press changes nothing: from Control Center, the App Switcher
    /// or a sheet, the first press only closes that.
    func goHomeChecked() async throws -> ToolResult {
        try await driver.goHome()
        try await Task.sleep(nanoseconds: 900_000_000)
        guard var last = await thumbNow() else { return .text("Pressed Home. (I couldn't take a screenshot to check that the Home Screen is showing.)") }
        for presses in 2...4 {
            try await driver.goHome()
            try await Task.sleep(nanoseconds: 900_000_000)
            guard let now = await thumbNow() else { return .text("Pressed Home \(presses) times. (I couldn't take a screenshot to check the last one.)") }
            if now.difference(to: last) < 0.05 {
                return .text(presses == 2 ? "On the Home Screen: a second press of Home changed nothing." : "On the Home Screen after \(presses - 1) presses of Home (the first ones closed what was open); one more changed nothing.")
            }
            last = now
        }
        return .error("Pressed Home 4 times and the screen kept changing, so I can't confirm the Home Screen is showing. Take a screenshot.")
    }

    // MARK: Keyboard

    func typeText(_ args: Args) async throws -> ToolResult {
        guard let text = try args.string("text") else { throw ToolError("Missing required argument 'text'.") }
        let untypeable = Array(Set(text.filter { HIDKeyboard.usage(for: $0) == nil }))
        let active = untypeable.isEmpty ? nil : try? await activeDriver()
        let viaClipboard = active is CoreDeviceDriver
        try await driver.typeText(text)
        var note = ""
        if viaClipboard {
            try await Task.sleep(nanoseconds: 900_000_000)
            if let capture = try? await driver.capture() {
                let (w, h) = ImageSizing.outputSize(points: capture.size, scale: config.defaultScale, maxDimension: config.maxDimension)
                let sp = Size(width: Double(w), height: Double(h))
                let items = (try? TextRecognizer.recognize(capture.image, space: sp)) ?? []
                if let allow = TextRecognizer.match("Allow Paste", in: items, index: 0) {
                    guard try args.bool("allow_paste") ?? false else {
                        space = sp
                        return .error("Nothing was typed yet: iOS is asking whether to allow pasting. Characters a US keyboard can't type (\(String(untypeable.prefix(10)))) go through the phone's clipboard, which this replaced. Tap \"Allow Paste\" (tap_text) to finish, or call type_text with allow_paste true next time. In the app's settings, Paste from Other Apps set to Allow stops the question.")
                    }
                    let p = try CoordinateMapper.map(Point(x: allow.box.midX, y: allow.box.midY), from: sp, into: Box(x: 0, y: 0, width: 1, height: 1))
                    try await driver.tap(at: p, count: 1)
                    note = " iOS asked to allow pasting, and I tapped Allow Paste."
                }
            }
            note += " The text went through the phone's clipboard (for \(String(untypeable.prefix(10)))), so what was on it before is gone."
        }
        if try args.bool("submit") ?? false {
            try await driver.press(.return, modifiers: [])
        }
        return .text("Typed \(text.count) characters.\(note)")
    }

    func pressKey(_ args: Args) async throws -> ToolResult {
        let keyName = try args.requireString("key")
        let mods = try Modifiers.parse(try args.strings("modifiers"))
        guard let key = NamedKey.parse(keyName) else {
            if keyName.count == 1, let c = keyName.first {
                try await driver.pressCharacter(c, modifiers: mods)
                let names = try args.strings("modifiers")
                return .text("Pressed \((names + [keyName]).joined(separator: "+")).")
            }
            throw ToolError("Unknown key '\(keyName)'. Use a single character (with modifiers for shortcuts such as cmd+w) or one of: \(NamedKey.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        try await driver.press(key, modifiers: mods)
        return .text("Pressed \(key.rawValue).")
    }

    // MARK: Apps

    func openApp(_ args: Args) async throws -> ToolResult {
        let name = try args.string("name")?.trimmingCharacters(in: .whitespaces)
        let bundleId = try args.string("bundle_id")?.trimmingCharacters(in: .whitespaces)
        let device = try args.string("device") ?? config.defaultDevice

        if let bundleId, !bundleId.isEmpty {
            // devicectl first: opening an app needs no input connection. The control route
            // (WebDriverAgent) when devicectl can't reach the device.
            var devicectlError: Error?
            if let d = try? devicectl.resolve(device) {
                do {
                    try devicectl.launch(bundleId: bundleId, device: d, terminateExisting: false)
                    return .text("Opened \(bundleId) on \(d.name).")
                } catch { devicectlError = error }
            }
            if (try? await driver.launch(bundleId: bundleId)) == true {
                return .text("Opened \(bundleId).")
            }
            throw devicectlError ?? ToolError("Couldn't open \(bundleId).")
        }
        guard let name, !name.isEmpty else { throw ToolError("Pass 'name' or 'bundle_id'.") }

        if let d = try? devicectl.resolve(device),
           let apps = try? devicectl.listApps(device: d),
           let app = DevicectlParser.findApp(apps, query: name) {
            do {
                try devicectl.launch(bundleId: app.bundleIdentifier, device: d, terminateExisting: false)
            } catch {
                if (try? await driver.launch(bundleId: app.bundleIdentifier)) != true { throw error }
            }
            return .text("Opened \(app.name ?? app.bundleIdentifier).")
        }

        // Without devicectl: Spotlight on the phone, type the name, open the top hit.
        try await driver.spotlight()
        try await Task.sleep(nanoseconds: 700_000_000)
        try await driver.typeText(name)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try await driver.press(.return, modifiers: [])
        try await Task.sleep(nanoseconds: 1_000_000_000)
        return .text("Searched Spotlight for '\(name)' and opened the top result.")
    }

    func listApps(_ args: Args) async throws -> ToolResult {
        let d = try devicectl.resolve(try args.string("device") ?? config.defaultDevice)
        var apps = try devicectl.listApps(device: d)
        if let f = try args.string("filter"), !f.isEmpty {
            apps = apps.filter { $0.bundleIdentifier.localizedCaseInsensitiveContains(f) || ($0.name ?? "").localizedCaseInsensitiveContains(f) }
        }
        let body: JSONValue = ["device": .string(d.name), "count": .int(apps.count), "apps": .array(apps.map(\.json))]
        return .text(body.jsonString())
    }

    func listDevices() async throws -> ToolResult {
        let devices = try devicectl.listDevices()
        return .text(JSONValue.array(devices.map(\.json)).jsonString())
    }

    // MARK: Native (XCTest) tools

    /// The element tree and alerts come from XCTest (WebDriverAgent), also when touches go
    /// through CoreDevice.
    func native() async throws -> NativeControl {
        if let n = try await activeDriver() as? NativeControl { return n }
        if let s = driver as? SmartDriver {
            do {
                return try await s.xctest()
            } catch {
                throw ToolError("The on-screen element tree and alerts need WebDriverAgent, which isn't available (\(error)). Use iphone_read_screen and iphone_tap_text, which read the screen with OCR.")
            }
        }
        throw ToolError("WebDriverAgent isn't connected.")
    }

    func control<T>(_ type: T.Type) async throws -> T {
        if let c = try await activeDriver() as? T { return c }
        if let c = try await native() as? T { return c }
        throw ToolError("The current backend can't do that.")
    }

    /// Screenshot pixels per device point.
    func pixelsPerPoint(_ n: NativeControl) async throws -> Double {
        let pts = try await n.screenSize()
        let s = try await currentSpace()
        return pts.width > 0 ? s.width / pts.width : 1
    }

    func uiTree(_ args: Args) async throws -> ToolResult {
        let n = try await native()
        var elements = try await n.uiTree()
        if try args.bool("all") != true {
            elements = elements.filter { $0.title != nil || !WDASource.structural.contains($0.type) }
        }
        if let f = try args.string("filter"), !f.isEmpty {
            elements = elements.filter { [$0.label, $0.name, $0.value].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(f) } }
        }
        let scale = try await pixelsPerPoint(n)
        let s = try await currentSpace()
        let body: JSONValue = [
            "width": .int(Int(s.width)), "height": .int(Int(s.height)),
            "elements": .array(elements.prefix(400).map { $0.json(scale: scale) }),
        ]
        let note = elements.count > 400 ? " (first 400 shown; use filter)" : ""
        return .text("\(elements.count) elements\(note). x/y are tap coordinates in a \(Int(s.width))×\(Int(s.height)) screenshot.\n" + body.jsonString())
    }

    func tapElement(_ args: Args) async throws -> ToolResult {
        let n = try await native()
        let query = try args.requireString("text")
        let elements = try await n.uiTree()
        guard let e = WDASource.match(query, in: elements, type: try args.string("type"), index: max(0, try args.int("index") ?? 0)) else {
            let seen = elements.compactMap(\.title).prefix(40).joined(separator: " | ")
            return .error("No element matches '\(query)'. On screen: \(seen.isEmpty ? "nothing labeled" : seen)")
        }
        let pts = try await n.screenSize()
        let p = Point(x: e.rect.midX / pts.width, y: e.rect.midY / pts.height)
        try await driver.tap(at: p, count: 1)
        return .text("Tapped \(e.type) '\(e.title ?? query)'.")
    }

    static let acceptButtons = ["Allow", "OK", "Allow Paste", "Allow While Using App", "Allow Once", "Continue", "Open", "Delete", "Turn On", "Join", "Trust", "Allow Full Access", "Send", "Done", "Yes"]
    static let dismissButtons = ["Don't Allow", "Don't Allow Paste", "Cancel", "Not Now", "Close", "Ask App Not to Track", "Later", "No", "Dismiss", "Ignore"]

    /// An alert read from the screen with OCR, for when WebDriverAgent isn't there: buttons with
    /// the usual alert labels, and the text above them in the middle of the screen.
    static func alertOnScreen(_ items: [TextItem], height: Double) -> (text: String, buttons: [TextItem])? {
        func norm(_ s: String) -> String { s.replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .whitespaces).lowercased() }
        let labels = Set((acceptButtons + dismissButtons).map(norm))
        let buttons = items.filter { labels.contains(norm($0.text)) && $0.box.midY > height * 0.2 && $0.box.midY < height * 0.95 }
        guard !buttons.isEmpty, let top = buttons.map(\.box.y).min() else { return nil }
        let body = items.filter { !buttons.contains($0) && $0.box.midY < top && $0.box.midY > top - height * 0.35 }
            .sorted { $0.box.y < $1.box.y }.map(\.text)
        return (body.joined(separator: " "), buttons)
    }

    func alertFromScreen(_ args: Args, action: String, why: String) async throws -> ToolResult {
        let capture = try await driver.capture()
        let (w, h) = ImageSizing.outputSize(points: capture.size, scale: config.defaultScale, maxDimension: config.maxDimension)
        let sp = Size(width: Double(w), height: Double(h))
        let items = try TextRecognizer.recognize(capture.image, space: sp)
        space = sp
        let caveat = "Read from the screen (WebDriverAgent isn't available: \(why.prefix(120))), so a regular button with an alert-like label can be taken for an alert."
        guard let found = Self.alertOnScreen(items, height: sp.height) else { return .text("No alert seen on the screen. \(caveat)") }
        let names = found.buttons.map(\.text)
        switch action {
        case "read":
            return .text(JSONValue.object(["text": .string(found.text), "buttons": .array(names.map { .string($0) }), "source": .string(caveat)]).jsonString())
        case "accept", "dismiss":
            let wanted = try args.string("button")
            let pool = action == "accept" ? Self.acceptButtons : Self.dismissButtons
            func norm(_ s: String) -> String { s.replacingOccurrences(of: "’", with: "'").lowercased() }
            let pick = wanted.flatMap { w in found.buttons.first { norm($0.text) == norm(w) } }
                ?? (wanted == nil ? found.buttons.first { b in pool.contains { norm($0) == norm(b.text) } } : nil)
            guard let pick else {
                throw ToolError("Couldn't find \(wanted.map { "'\($0)'" } ?? "a button to \(action) with") on the alert. Buttons seen: \(names.joined(separator: ", ")).")
            }
            let p = try CoordinateMapper.map(Point(x: pick.box.midX, y: pick.box.midY), from: sp, into: Box(x: 0, y: 0, width: 1, height: 1))
            try await driver.tap(at: p, count: 1)
            return .text("Tapped '\(pick.text)' on the alert '\(found.text)'. \(caveat)")
        default:
            throw ToolError("action must be read, accept or dismiss.")
        }
    }

    func alert(_ args: Args) async throws -> ToolResult {
        let action = (try args.string("action") ?? "read").lowercased()
        let n: NativeControl
        do { n = try await native() } catch { return try await alertFromScreen(args, action: action, why: String(describing: error)) }
        guard let current = try await n.alert() else { return .text("No alert is showing.") }
        switch action {
        case "read":
            return .text(JSONValue.object(["text": .string(current.text), "buttons": .array(current.buttons.map { .string($0) })]).jsonString())
        case "accept", "dismiss":
            let button = try args.string("button")
            if let button, !current.buttons.contains(where: { $0.caseInsensitiveCompare(button) == .orderedSame }) {
                throw ToolError("The alert has no '\(button)' button. Buttons: \(current.buttons.joined(separator: ", ")).")
            }
            try await n.respondToAlert(accept: action == "accept", button: button)
            return .text("\(action == "accept" ? "Accepted" : "Dismissed") the alert '\(current.text)'\(button.map { " with \($0)" } ?? "").")
        default:
            throw ToolError("action must be read, accept or dismiss.")
        }
    }

    func closeApp(_ args: Args) async throws -> ToolResult {
        var bundleId = try args.string("bundle_id")
        if bundleId == nil || bundleId!.isEmpty {
            guard let name = try args.string("name"), !name.isEmpty else { throw ToolError("Pass 'bundle_id' or 'name'.") }
            let d = try devicectl.resolve(try args.string("device") ?? config.defaultDevice)
            guard let app = DevicectlParser.findApp(try devicectl.listApps(device: d), query: name) else {
                throw ToolError("No app named '\(name)' found. Try iphone_list_apps.")
            }
            bundleId = app.bundleIdentifier
        }
        var ok: Bool
        // devicectl first (no input connection needed), then the control route.
        if let d = try? devicectl.resolve(try args.string("device") ?? config.defaultDevice),
           let quit = try? devicectl.terminate(bundleId: bundleId!, device: d) {
            ok = quit
        } else {
            ok = try await control(AppControl.self).terminate(bundleId: bundleId!)
        }
        return .text(ok ? "Quit \(bundleId!)." : "\(bundleId!) wasn't running.")
    }

    // MARK: Waiting

    func waitFor(_ args: Args) async throws -> ToolResult {
        let timeout = min(max(try args.double("timeout") ?? 10, 0.5), 60)
        let text = try args.string("text")
        let gone = try args.bool("gone") ?? false
        let until = (try args.string("until") ?? (text == nil ? "changes" : "text")).lowercased()
        let condition: WaitCondition
        switch until {
        case "text":
            guard let text, !text.isEmpty else { throw ToolError("Pass 'text' to wait for.") }
            condition = gone ? .textDisappears(text) : .textAppears(text)
        case "changes": condition = .changes
        case "settles": condition = .settles
        default: throw ToolError("until must be text, changes or settles.")
        }
        let baseline = lastThumbnail
        var previous: Thumbnail?
        let start = Date()
        var lastCapture: Capture?
        var met = false
        while true {
            let capture = try await driver.capture()
            lastCapture = capture
            let thumb = Thumbnail(capture.image)
            switch condition {
            case .textAppears(let q), .textDisappears(let q):
                let space = Size(width: capture.size.width, height: capture.size.height)
                let items = try TextRecognizer.recognize(capture.image, space: space, fast: false)
                var found = TextRecognizer.match(q, in: items) != nil
                if !found, let n = try? await activeDriver() as? NativeControl, let tree = try? await n.uiTree() {
                    found = WDASource.match(q, in: tree) != nil
                }
                met = (condition == .textAppears(q)) ? found : !found
            case .changes:
                if let baseline, let thumb {
                    met = thumb.difference(to: baseline) > WaitCondition.changeThreshold
                } else if previous == nil {
                    met = false
                } else if let p = previous, let thumb {
                    met = thumb.difference(to: p) > WaitCondition.changeThreshold
                }
            case .settles:
                if let p = previous, let thumb { met = thumb.difference(to: p) <= WaitCondition.changeThreshold }
            }
            previous = thumb ?? previous
            if met || Date().timeIntervalSince(start) >= timeout { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        var content: [ToolContent] = []
        if let lastCapture {
            let r = try render(lastCapture, scale: config.defaultScale, maxDimension: config.maxDimension, format: .png)
            content.append(.image(data: r.data, mimeType: r.format.mimeType))
            content.append(.text("Screenshot is \(r.width)×\(r.height) px."))
        }
        let secs = String(format: "%.1f", Date().timeIntervalSince(start))
        let what: String
        switch condition {
        case .textAppears(let q): what = "'\(q)' to appear"
        case .textDisappears(let q): what = "'\(q)' to disappear"
        case .changes: what = "the screen to change"
        case .settles: what = "the screen to settle"
        }
        if met {
            content.insert(.text("Done waiting for \(what) after \(secs) s."), at: 0)
            return ToolResult(content: content)
        }
        content.insert(.text("Timed out after \(secs) s waiting for \(what)."), at: 0)
        return ToolResult(content: content, isError: true)
    }

    func status() async throws -> ToolResult {
        var s = await driver.status()
        s["serverVersion"] = .string(Version.current)
        if let devices = try? devicectl.listDevices() {
            s["pairedDevices"] = .array(devices.filter(\.isPhoneOrPad).map(\.json))
        } else {
            s["pairedDevices"] = "unavailable (Xcode's devicectl not found or failed)"
        }
        return .text(JSONValue.object(s).jsonString(pretty: true))
    }
}
