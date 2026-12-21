import CoreGraphics
import Foundation
import MCPKit

public struct ServerConfig {
    public enum Backend: String { case auto, mirroring, wda }

    public var backend: Backend = .auto
    /// WebDriverAgent address. When nil it is found through Xcode's device tunnel.
    public var wdaURL: URL?
    public var wdaBundleId: String?
    public var defaultDevice: String?
    public var defaultScale: Double = 2
    public var maxDimension: Double = 1568
    public var restoreCursor = true
    public var dragMode: MirroringDriver.DragMode = .auto
    public var invertScroll = false

    public init() {}

    public static func parseBackend(_ s: String) -> Backend? {
        switch s.lowercased() {
        case "auto": return .auto
        case "mirroring", "iphone-mirroring", "mirror": return .mirroring
        case "wda", "webdriveragent": return .wda
        default: return nil
        }
    }

    public static func parseURL(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("http://") || t.hasPrefix("https://") else { return nil }
        return URL(string: t.hasSuffix("/") ? t : t + "/")
    }

    static func flag(_ s: String?) -> Bool? {
        guard let s = s?.lowercased() else { return nil }
        if ["1", "true", "yes", "on"].contains(s) { return true }
        if ["0", "false", "no", "off"].contains(s) { return false }
        return nil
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
        if let r = flag(env["IPHONE_MCP_RESTORE_CURSOR"]) { c.restoreCursor = r }
        if let m = env["IPHONE_MCP_DRAG_MODE"].flatMap({ MirroringDriver.DragMode(rawValue: $0.lowercased()) }) { c.dragMode = m }
        if let i = flag(env["IPHONE_MCP_INVERT_SCROLL"]) { c.invertScroll = i }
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

    public init(config: ServerConfig, driver: PhoneDriver? = nil, devicectl: Devicectl = Devicectl()) {
        self.config = config
        self.devicectl = devicectl
        if let driver {
            self.driver = driver
            return
        }
        let mirroring = MirroringDriver()
        mirroring.restoreCursor = config.restoreCursor
        mirroring.dragMode = config.dragMode
        mirroring.invertWheel = config.invertScroll
        let locator = WDALocator(devicectl: devicectl, device: config.defaultDevice, bundleId: config.wdaBundleId)
        switch config.backend {
        case .mirroring:
            self.driver = mirroring
        case .wda:
            self.driver = AutoDriver(locator: locator, explicitURL: config.wdaURL, mirroring: nil)
        case .auto:
            self.driver = AutoDriver(locator: locator, explicitURL: config.wdaURL, mirroring: mirroring)
        }
    }

    /// The driver actually in use (resolving the automatic choice).
    func activeDriver() async throws -> PhoneDriver {
        if let auto = driver as? AutoDriver { return try await auto.resolve() }
        return driver
    }

    public static let instructions = """
    Controls the user's iPhone from their Mac. Start with iphone_screenshot (or iphone_read_screen for \
    the text on screen with tap coordinates). All x/y coordinates are pixels in the most recent \
    screenshot, origin at the top-left. After each action, take a new screenshot to check the result. \
    Prefer iphone_tap_text for buttons and labels, iphone_open_app to open apps, and iphone_home to get \
    back to the Home Screen. Scrolling 'down' shows content further down the page.
    """

    // MARK: Schemas

    static func schema(_ props: [String: JSONValue], required: [String] = []) -> JSONValue {
        ["type": "object", "properties": .object(props), "required": .array(required.map { .string($0) }), "additionalProperties": false]
    }

    static func num(_ d: String) -> JSONValue { ["type": "number", "description": .string(d)] }
    static func str(_ d: String) -> JSONValue { ["type": "string", "description": .string(d)] }
    static func boolean(_ d: String) -> JSONValue { ["type": "boolean", "description": .string(d)] }

    public var tools: [ToolDefinition] { Self.all }

    public static let all: [ToolDefinition] = [
        ToolDefinition(name: "iphone_status", title: "iPhone status",
                       description: "Shows whether the iPhone can be seen and controlled: backend, macOS permissions (Accessibility, Screen Recording), the iPhone Mirroring window or WebDriverAgent connection, and paired devices.",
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
                       description: "Types text into the focused field on the iPhone. Tap the field first. Newlines press Return.",
                       inputSchema: schema([
                           "text": str("Text to type."),
                           "submit": boolean("Press Return after typing. Default false."),
                       ], required: ["text"])),
        ToolDefinition(name: "iphone_press_key", title: "Press key",
                       description: "Presses a key: return, tab, space, delete, forward_delete, escape, up, down, left, right, home, end, page_up, page_down, optionally with modifiers.",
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
                       description: "Opens Control Center (iPhone Mirroring needs macOS 27 or later for this).", inputSchema: schema([:])),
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
        ToolDefinition(name: "iphone_list_devices", title: "List devices",
                       description: "Lists iPhones and other devices paired with this Mac in Xcode (devicectl).",
                       inputSchema: schema([:]), readOnly: true),
        ToolDefinition(name: "iphone_wait", title: "Wait",
                       description: "Waits a number of seconds (at most 30) for the screen to settle.",
                       inputSchema: schema(["seconds": num("Seconds to wait.")], required: ["seconds"]), readOnly: true),
    ]

    // MARK: Dispatch

    public func call(name: String, arguments: [String: JSONValue]) async -> ToolResult {
        let args = Args(arguments)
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
            case "iphone_home":
                try await driver.goHome()
                return .text("Went to the Home Screen.")
            case "iphone_app_switcher":
                try await driver.appSwitcher()
                return .text("Opened the App Switcher.")
            case "iphone_spotlight":
                try await driver.spotlight()
                return .text("Opened Spotlight. Type with iphone_type_text.")
            case "iphone_control_center":
                try await driver.controlCenter()
                return .text("Opened Control Center.")
            case "iphone_open_app": return try await openApp(args)
            case "iphone_list_apps": return try await listApps(args)
            case "iphone_list_devices": return try await listDevices()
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
        let amount = try args.double("amount") ?? (horizontal ? s.width : s.height) * 0.5
        let center = Point(x: try args.double("x") ?? s.width / 2, y: try args.double("y") ?? s.height / 2)
        let limit = horizontal ? s.width : s.height
        let (from, to) = dir.drag(center: center, distance: min(max(amount, 10), limit * 0.9))
        func clamp(_ p: Point) -> Point { Point(x: min(max(p.x, 1), s.width - 1), y: min(max(p.y, 1), s.height - 1)) }
        let a = try CoordinateMapper.map(clamp(from), from: s, into: Box(x: 0, y: 0, width: 1, height: 1))
        let b = try CoordinateMapper.map(clamp(to), from: s, into: Box(x: 0, y: 0, width: 1, height: 1))
        try await driver.drag(from: a, to: b, duration: 0.35, hold: 0)
        return .text("Scrolled \(dir.rawValue).")
    }

    // MARK: Keyboard

    func typeText(_ args: Args) async throws -> ToolResult {
        guard let text = try args.string("text") else { throw ToolError("Missing required argument 'text'.") }
        try await driver.typeText(text)
        if try args.bool("submit") ?? false {
            try await driver.press(.return, modifiers: [])
        }
        return .text("Typed \(text.count) characters.")
    }

    func pressKey(_ args: Args) async throws -> ToolResult {
        let keyName = try args.requireString("key")
        guard let key = NamedKey.parse(keyName) else {
            throw ToolError("Unknown key '\(keyName)'. Use one of: \(NamedKey.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let mods = try Modifiers.parse(try args.strings("modifiers"))
        try await driver.press(key, modifiers: mods)
        return .text("Pressed \(key.rawValue).")
    }

    // MARK: Apps

    func openApp(_ args: Args) async throws -> ToolResult {
        let name = try args.string("name")?.trimmingCharacters(in: .whitespaces)
        let bundleId = try args.string("bundle_id")?.trimmingCharacters(in: .whitespaces)
        let device = try args.string("device") ?? config.defaultDevice

        if let bundleId, !bundleId.isEmpty {
            if try await driver.launch(bundleId: bundleId) {
                return .text("Opened \(bundleId).")
            }
            let d = try devicectl.resolve(device)
            try devicectl.launch(bundleId: bundleId, device: d, terminateExisting: false)
            return .text("Opened \(bundleId) on \(d.name).")
        }
        guard let name, !name.isEmpty else { throw ToolError("Pass 'name' or 'bundle_id'.") }

        if try await activeDriver() is WDADriver {
            let d = try devicectl.resolve(device)
            let apps = try devicectl.listApps(device: d)
            guard let app = DevicectlParser.findApp(apps, query: name) else {
                throw ToolError("No app named '\(name)' found on \(d.name). Try iphone_list_apps.")
            }
            _ = try await driver.launch(bundleId: app.bundleIdentifier)
            return .text("Opened \(app.name ?? app.bundleIdentifier).")
        }

        // iPhone Mirroring: Spotlight, type the name, open the top hit.
        try await driver.spotlight()
        try await Task.sleep(nanoseconds: 700_000_000)
        try await driver.typeText(name)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try await driver.press(.return, modifiers: [])
        try await Task.sleep(nanoseconds: 1_000_000_000)
        return .text("Searched Spotlight for '\(name)' and opened the top result. Take a screenshot to confirm.")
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

    func status() async throws -> ToolResult {
        var s = await driver.status()
        s["serverVersion"] = .string(Version.current)
        if let app = Permissions.responsibleAppName() { s["permissionsBelongTo"] = .string(app) }
        if let devices = try? devicectl.listDevices() {
            s["pairedDevices"] = .array(devices.filter(\.isPhoneOrPad).map(\.json))
        } else {
            s["pairedDevices"] = "unavailable (Xcode's devicectl not found or failed)"
        }
        return .text(JSONValue.object(s).jsonString(pretty: true))
    }
}
