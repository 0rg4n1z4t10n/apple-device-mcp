import Foundation
import MCPKit

/// Finds a running WebDriverAgent, starting the installed runner through devicectl if needed.
/// WebDriverAgent is reached over Xcode's own CoreDevice tunnel (the phone's tunnel IPv6
/// address), so no port-forwarding tool is needed; 127.0.0.1:8100 is tried too, for people who
/// forward the port themselves.
public final class WDALocator {
    let devicectl: Devicectl
    let device: String?
    let bundleId: String?
    let port: Int

    public init(devicectl: Devicectl, device: String?, bundleId: String?, port: Int = 8100) {
        self.devicectl = devicectl
        self.device = device
        self.bundleId = bundleId
        self.port = port
    }

    public static func url(host: String, port: Int) -> URL? {
        let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return URL(string: "http://\(h):\(port)/")
    }

    /// The installed WebDriverAgent runner: the configured bundle id, or any `*WebDriverAgentRunner*.xctrunner`.
    public static func findRunner(in apps: [AppInfo], preferred: String?) -> AppInfo? {
        if let preferred, let a = apps.first(where: { $0.bundleIdentifier == preferred }) { return a }
        return apps.first {
            let b = $0.bundleIdentifier.lowercased()
            return b.contains("webdriveragentrunner") && b.hasSuffix(".xctrunner")
        }
    }

    func candidates(_ d: DeviceInfo?) -> [URL] {
        var urls: [URL] = []
        if let ip = d?.tunnelIPAddress, let u = Self.url(host: ip, port: port) { urls.append(u) }
        if let u = Self.url(host: "127.0.0.1", port: port) { urls.append(u) }
        return urls
    }

    static func reachable(_ url: URL, timeout: TimeInterval = 3) async -> Bool {
        var req = URLRequest(url: url.appendingPathComponent("status"), timeoutInterval: timeout)
        req.httpMethod = "GET"
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200
        else { return false }
        return (try? JSONValue.parse(data))?["value"] != nil
    }

    public func locate(explicit: URL?, launch: Bool) async throws -> URL {
        if let explicit {
            if await Self.reachable(explicit) { return explicit }
            if !launch { throw ToolError("WebDriverAgent isn't answering at \(explicit.absoluteString).") }
        }
        let d = try devicectl.resolve(device)
        let urls = explicit.map { [$0] } ?? candidates(d)
        for u in urls {
            if await Self.reachable(u) { return u }
        }
        guard launch else { throw ToolError("WebDriverAgent isn't running on \(d.name).") }

        let apps = try devicectl.listApps(device: d)
        guard let runner = Self.findRunner(in: apps, preferred: bundleId) else {
            throw ToolError("WebDriverAgent isn't installed on \(d.name). Sign and install the WebDriverAgentRunner from the release (see the iPhone README).")
        }
        try devicectl.launch(bundleId: runner.bundleIdentifier, device: d, terminateExisting: true)
        // The runner takes a few seconds to start its HTTP server; the tunnel address can change too.
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let fresh = (try? devicectl.resolve(device)) ?? d
            for u in explicit.map({ [$0] }) ?? candidates(fresh) {
                if await Self.reachable(u) { return u }
            }
        }
        throw ToolError("Started \(runner.bundleIdentifier) on \(d.name), but WebDriverAgent didn't answer within 30 s. Check that the phone is unlocked, Developer Mode is on, and Settings > Developer > Enable UI Automation is on.")
    }
}

/// Native control of the phone: connects to WebDriverAgent (Apple's XCTest UI automation running
/// on the phone) on first use, starting the installed runner through devicectl if needed.
public final class NativeDriver: PhoneDriver {
    public var name: String { "webdriveragent" }
    let locator: WDALocator
    let explicitURL: URL?
    private(set) var connected: WDADriver?
    private var connectedNote: String?

    public init(locator: WDALocator, explicitURL: URL?) {
        self.locator = locator
        self.explicitURL = explicitURL
    }

    public func resolve() async throws -> PhoneDriver {
        if let connected { return connected }
        let url = try await locator.locate(explicit: explicitURL, launch: true)
        let d = WDADriver(baseURL: url)
        connected = d
        connectedNote = "Connected to WebDriverAgent at \(url.absoluteString)."
        return d
    }

    public func status() async -> [String: JSONValue] {
        do {
            var s = try await resolve().status()
            if let connectedNote { s["connection"] = .string(connectedNote) }
            return s
        } catch {
            return ["backend": "webdriveragent", "error": .string(String(describing: error))]
        }
    }

    /// Runs `op` on the connected driver; if WebDriverAgent went away (the runner was killed or the
    /// phone reconnected), reconnects once and tries again.
    func with<T>(_ op: (PhoneDriver) async throws -> T) async throws -> T {
        let d = try await resolve()
        do {
            return try await op(d)
        } catch let e as ToolError where e.message.hasPrefix("Can't reach WebDriverAgent") {
            connected = nil
            return try await op(try await resolve())
        }
    }

    public func capture() async throws -> Capture { try await with { try await $0.capture() } }
    public func tap(at p: Point, count: Int) async throws { try await with { try await $0.tap(at: p, count: count) } }
    public func longPress(at p: Point, duration: Double) async throws { try await with { try await $0.longPress(at: p, duration: duration) } }
    public func drag(from a: Point, to b: Point, duration: Double, hold: Double) async throws {
        try await with { try await $0.drag(from: a, to: b, duration: duration, hold: hold) }
    }
    public func typeText(_ text: String) async throws { try await with { try await $0.typeText(text) } }
    public func press(_ key: NamedKey, modifiers: Modifiers) async throws { try await with { try await $0.press(key, modifiers: modifiers) } }
    public func goHome() async throws { try await with { try await $0.goHome() } }
    public func appSwitcher() async throws { try await with { try await $0.appSwitcher() } }
    public func spotlight() async throws { try await with { try await $0.spotlight() } }
    public func controlCenter() async throws { try await with { try await $0.controlCenter() } }
    public func launch(bundleId: String) async throws -> Bool { try await with { try await $0.launch(bundleId: bundleId) } }
}
