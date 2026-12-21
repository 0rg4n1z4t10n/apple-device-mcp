import CoreGraphics
import Foundation
import MCPKit

/// Builds the WebDriver (W3C) requests WebDriverAgent understands. Kept separate from the
/// network code so it can be unit tested.
public enum WDARequests {
    /// Points are in device points.
    public static func tap(_ p: Point, count: Int) -> JSONValue {
        var actions: [JSONValue] = [["type": "pointerMove", "duration": 0, "x": .double(p.x.rounded()), "y": .double(p.y.rounded())]]
        for i in 0..<max(1, count) {
            if i > 0 { actions.append(["type": "pause", "duration": 60]) }
            actions.append(["type": "pointerDown", "button": 0])
            actions.append(["type": "pause", "duration": 60])
            actions.append(["type": "pointerUp", "button": 0])
        }
        return pointer(actions)
    }

    public static func longPress(_ p: Point, duration: Double) -> JSONValue {
        pointer([
            ["type": "pointerMove", "duration": 0, "x": .double(p.x.rounded()), "y": .double(p.y.rounded())],
            ["type": "pointerDown", "button": 0],
            ["type": "pause", "duration": .int(Int(duration * 1000))],
            ["type": "pointerUp", "button": 0],
        ])
    }

    public static func drag(from a: Point, to b: Point, duration: Double, hold: Double) -> JSONValue {
        pointer([
            ["type": "pointerMove", "duration": 0, "x": .double(a.x.rounded()), "y": .double(a.y.rounded())],
            ["type": "pointerDown", "button": 0],
            ["type": "pause", "duration": .int(max(0, Int(hold * 1000)))],
            ["type": "pointerMove", "duration": .int(max(1, Int(duration * 1000))), "x": .double(b.x.rounded()), "y": .double(b.y.rounded())],
            ["type": "pointerUp", "button": 0],
        ])
    }

    static func pointer(_ actions: [JSONValue]) -> JSONValue {
        ["actions": [[
            "type": "pointer",
            "id": "finger1",
            "parameters": ["pointerType": "touch"],
            "actions": .array(actions),
        ]]]
    }

    /// WebDriverAgent types an array of strings, one per character.
    public static func keys(_ text: String) -> JSONValue {
        ["value": .array(text.map { .string(String($0)) }), "frequency": 30]
    }
}

/// Sees and drives the phone through WebDriverAgent, the XCUITest-based agent from Appium,
/// running on the phone and reachable over HTTP (for example after `iproxy 8100 8100` or
/// `go-ios forward 8100 8100`). It sends real touch and key events to the phone itself.
public final class WDADriver: PhoneDriver, NativeControl {
    public let name = "webdriveragent"
    public let baseURL: URL
    private var sessionId: String?
    private var cachedSize: Size?
    private let session: URLSession

    public init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config)
    }

    // MARK: HTTP

    @discardableResult
    func request(_ method: String, _ path: String, _ body: JSONValue? = nil, timeout: TimeInterval = 60) async throws -> JSONValue {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw ToolError("Bad WebDriverAgent path \(path).") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        let defaultBody: JSONValue? = method == "POST" ? .object([:]) : Optional<JSONValue>.none
        if let body = body ?? defaultBody {
            req.httpBody = Data(body.jsonString().utf8)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw ToolError("Can't reach WebDriverAgent at \(baseURL.absoluteString): \(error.localizedDescription). Start WebDriverAgent on the phone and forward its port (for example `iproxy 8100 8100`).")
        }
        let json = (try? JSONValue.parse(data)) ?? .null
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let err = json["value"]?["error"]?.stringValue ?? "HTTP \(http.statusCode)"
            let msg = json["value"]?["message"]?.stringValue ?? ""
            if err == "invalid session id" { sessionId = nil }
            throw ToolError("WebDriverAgent error: \(err) \(msg)".trimmingCharacters(in: .whitespaces))
        }
        return json
    }

    func ensureSession() async throws -> String {
        if let sessionId { return sessionId }
        let r = try await request("POST", "session", ["capabilities": ["alwaysMatch": [:], "firstMatch": [[:]]]])
        guard let sid = r["sessionId"]?.stringValue ?? r["value"]?["sessionId"]?.stringValue else {
            throw ToolError("WebDriverAgent didn't return a session.")
        }
        sessionId = sid
        return sid
    }

    /// Runs a session request, starting a new session once if the old one went away.
    @discardableResult
    func sessionRequest(_ method: String, _ suffix: String, _ body: JSONValue? = nil) async throws -> JSONValue {
        let sid = try await ensureSession()
        do {
            return try await request(method, "session/\(sid)/\(suffix)", body)
        } catch {
            if sessionId == nil {
                let fresh = try await ensureSession()
                return try await request(method, "session/\(fresh)/\(suffix)", body)
            }
            throw error
        }
    }

    public func screenSize() async throws -> Size {
        if let cachedSize { return cachedSize }
        let r = try await sessionRequest("GET", "window/size")
        guard let w = r["value"]?["width"]?.doubleValue, let h = r["value"]?["height"]?.doubleValue, w > 0, h > 0 else {
            throw ToolError("WebDriverAgent didn't report the screen size.")
        }
        let s = Size(width: w, height: h)
        cachedSize = s
        return s
    }

    func devicePoint(_ p: Point) async throws -> Point {
        let s = try await screenSize()
        return Point(x: min(max(p.x, 0), 1) * s.width, y: min(max(p.y, 0), 1) * s.height)
    }

    // MARK: PhoneDriver

    public func status() async -> [String: JSONValue] {
        var s: [String: JSONValue] = ["backend": .string(name), "url": .string(baseURL.absoluteString)]
        do {
            let r = try await request("GET", "status", timeout: 5)
            s["reachable"] = true
            if let ios = r["value"]?["os"]?["version"]?.stringValue { s["iosVersion"] = .string(ios) }
            if let ready = r["value"]?["ready"]?.boolValue { s["ready"] = .bool(ready) }
        } catch {
            s["reachable"] = false
            s["error"] = .string(String(describing: error))
        }
        return s
    }

    public func capture() async throws -> Capture {
        let r = try await request("GET", "screenshot")
        guard let b64 = r["value"]?.stringValue, let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
            throw ToolError("WebDriverAgent returned no screenshot.")
        }
        let image = try ImageCodec.decode(data)
        let size = (try? await screenSize()) ?? Size(width: Double(image.width), height: Double(image.height))
        return Capture(image: image, size: size)
    }

    public func tap(at p: Point, count: Int) async throws {
        try await sessionRequest("POST", "actions", WDARequests.tap(devicePoint(p), count: count))
    }

    public func longPress(at p: Point, duration: Double) async throws {
        try await sessionRequest("POST", "actions", WDARequests.longPress(devicePoint(p), duration: duration))
    }

    public func drag(from a: Point, to b: Point, duration: Double, hold: Double) async throws {
        try await sessionRequest("POST", "actions", WDARequests.drag(from: devicePoint(a), to: devicePoint(b), duration: duration, hold: hold))
    }

    public func typeText(_ text: String) async throws {
        try await sessionRequest("POST", "wda/keys", WDARequests.keys(text))
    }

    public func press(_ key: NamedKey, modifiers: Modifiers) async throws {
        guard modifiers.isEmpty, let s = key.wdaString else {
            throw ToolError("WebDriverAgent can only press return, tab, space, delete and forward_delete, without modifiers.")
        }
        try await typeText(s)
    }

    public func goHome() async throws {
        try await request("POST", "wda/homescreen")
    }

    public func appSwitcher() async throws {
        // Swipe up from the bottom edge and pause halfway, like a finger does.
        try await drag(from: Point(x: 0.5, y: 0.995), to: Point(x: 0.5, y: 0.6), duration: 0.6, hold: 0.05)
        try await Task.sleep(nanoseconds: 600_000_000)
    }

    public func spotlight() async throws {
        try await goHome()
        try await Task.sleep(nanoseconds: 500_000_000)
        try await drag(from: Point(x: 0.5, y: 0.35), to: Point(x: 0.5, y: 0.65), duration: 0.3, hold: 0.02)
        try await Task.sleep(nanoseconds: 500_000_000)
    }

    public func controlCenter() async throws {
        // Swipe down from the top-right corner.
        try await drag(from: Point(x: 0.9, y: 0.005), to: Point(x: 0.9, y: 0.5), duration: 0.35, hold: 0.02)
        try await Task.sleep(nanoseconds: 500_000_000)
    }

    public func launch(bundleId: String) async throws -> Bool {
        try await sessionRequest("POST", "wda/apps/launch", ["bundleId": .string(bundleId)])
        return true
    }

    // MARK: NativeControl

    public func uiTree() async throws -> [UIElement] {
        let r = try await sessionRequest("GET", "source?format=json")
        guard let root = r["value"], root != .null else { throw ToolError("WebDriverAgent returned no UI tree.") }
        let size = try? await screenSize()
        return WDASource.flatten(root, screen: size)
    }

    public func alert() async throws -> (text: String, buttons: [String])? {
        let r: JSONValue
        do {
            r = try await sessionRequest("GET", "alert/text")
        } catch {
            if String(describing: error).contains("no such alert") { return nil }
            throw error
        }
        guard let text = r["value"]?.stringValue else { return nil }
        let b = try? await sessionRequest("GET", "wda/alert/buttons")
        let buttons = b?["value"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return (text, buttons)
    }

    public func respondToAlert(accept: Bool, button: String?) async throws {
        var body: JSONValue = [:]
        if let button, !button.isEmpty { body = ["name": .string(button)] }
        try await sessionRequest("POST", accept ? "alert/accept" : "alert/dismiss", body)
    }

    /// Presses a button by WebDriverAgent's own name: on tvOS up, down, left, right, select,
    /// menu, home and playpause (the Siri Remote); on iOS home, volumeUp, volumeDown.
    public func pressButton(named name: String, duration: Double? = nil) async throws {
        var body: [String: JSONValue] = ["name": .string(name)]
        if let duration { body["duration"] = .double(duration) }
        _ = try await sessionRequest("POST", "wda/pressButton", .object(body))
    }

    /// The device's clipboard text through WebDriverAgent (wda/getPasteboard, base64).
    public func pasteboardText() async throws -> String {
        let r = try await sessionRequest("POST", "wda/getPasteboard", ["contentType": "plaintext"])
        guard let b64 = r["value"]?.stringValue, let d = Data(base64Encoded: b64) else { return "" }
        return String(decoding: d, as: UTF8.self)
    }

    public func setPasteboard(_ text: String) async throws {
        _ = try await sessionRequest("POST", "wda/setPasteboard",
                                     ["content": .string(Data(text.utf8).base64EncodedString()), "contentType": "plaintext"])
    }

    public func pressButton(_ button: HardwareButton) async throws {
        try await sessionRequest("POST", "wda/pressButton", ["name": .string(button.wdaName)])
    }

    public func setLocked(_ locked: Bool) async throws {
        try await request("POST", locked ? "wda/lock" : "wda/unlock")
    }

    public func terminate(bundleId: String) async throws -> Bool {
        let r = try await sessionRequest("POST", "wda/apps/terminate", ["bundleId": .string(bundleId)])
        return r["value"]?.boolValue ?? true
    }

    public func activeApp() async throws -> [String: JSONValue] {
        let r = try await request("GET", "wda/activeAppInfo")
        return r["value"]?.objectValue ?? [:]
    }
}
