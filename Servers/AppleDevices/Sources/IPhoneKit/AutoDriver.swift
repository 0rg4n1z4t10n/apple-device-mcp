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
    public func scrollDrag(from a: Point, to b: Point) async throws {
        try await with { try await $0.scrollDrag(from: a, to: b) }
    }
    public func typeText(_ text: String) async throws { try await with { try await $0.typeText(text) } }
    public func press(_ key: NamedKey, modifiers: Modifiers) async throws { try await with { try await $0.press(key, modifiers: modifiers) } }
    public func pressCharacter(_ c: Character, modifiers: Modifiers) async throws { try await with { try await $0.pressCharacter(c, modifiers: modifiers) } }
    public func goHome() async throws { try await with { try await $0.goHome() } }
    public func appSwitcher() async throws { try await with { try await $0.appSwitcher() } }
    public func spotlight() async throws { try await with { try await $0.spotlight() } }
    public func controlCenter() async throws { try await with { try await $0.controlCenter() } }
    public func launch(bundleId: String) async throws -> Bool { try await with { try await $0.launch(bundleId: bundleId) } }
}

/// Picks how to control the phone on first use: Device Hub's CoreDevice input service when this
/// Mac and phone offer it (nothing on the phone), otherwise WebDriverAgent (XCTest).
public final class SmartDriver: PhoneDriver {
    public var name: String { chosen?.name ?? "auto" }
    let coreDevice: CoreDeviceDriver?
    let wda: NativeDriver?
    let devicectl: Devicectl
    let deviceQuery: String?
    private(set) var chosen: PhoneDriver?
    private(set) var choiceNote: String?
    /// Set when the phone turned CoreDevice remote control down (for example iOS 26).
    private(set) var coreDeviceRuledOut: String?

    public init(coreDevice: CoreDeviceDriver?, wda: NativeDriver?, devicectl: Devicectl, device: String?) {
        self.coreDevice = coreDevice
        self.wda = wda
        self.devicectl = devicectl
        self.deviceQuery = device
    }

    /// The phone's picture over USB (QuickTime's route), for when the control route can't show it.
    func usbCapture() async throws -> Capture {
        let d = try? devicectl.resolve(deviceQuery)
        let image = try await USBScreenCapture.shared.frame(udid: d?.udid, name: d?.name ?? deviceQuery)
        return USBScreenCapture.capture(from: image)
    }

    public func resolve() async throws -> PhoneDriver {
        if let chosen { return chosen }
        var reasons: [String] = []
        if let ruledOut = coreDeviceRuledOut {
            reasons.append("Device Hub input service: \(ruledOut)")
        } else if let cd = coreDevice {
            if CoreDeviceDriver.frameworkAvailable {
                do {
                    try cd.checkSupported()
                    _ = try cd.socket(CoreDeviceHIDWire.digitizerFeature)
                    chosen = cd
                    choiceNote = "Using Device Hub's input service over CoreDevice."
                    return cd
                } catch {
                    reasons.append("Device Hub input service: \(error)")
                }
            } else {
                reasons.append("Device Hub input service: Xcode 27's CoreDevice framework isn't installed on this Mac.")
            }
        }
        if let w = wda {
            do {
                _ = try await w.resolve()
                chosen = w
                choiceNote = "Using WebDriverAgent (XCTest)." + (reasons.isEmpty ? "" : " " + reasons.joined(separator: " "))
                return w
            } catch {
                reasons.append("WebDriverAgent: \(error)")
            }
        }
        throw ToolError("Can't control the iPhone. " + reasons.joined(separator: " "))
    }

    /// The XCTest connection, for the element tree and alerts, even when touches use CoreDevice.
    public func xctest() async throws -> WDADriver {
        guard let wda else { throw ToolError("WebDriverAgent is turned off (--backend coredevice).") }
        guard let d = try await wda.resolve() as? WDADriver else { throw ToolError("WebDriverAgent isn't connected.") }
        return d
    }

    func with<T>(_ op: (PhoneDriver) async throws -> T) async throws -> T {
        do {
            return try await op(try await resolve())
        } catch let e as RemoteControlUnavailable {
            // The phone turned Device Hub input down; switch to WebDriverAgent if it's there.
            guard chosen === coreDevice, coreDevice != nil else { throw ToolError(e.description) }
            coreDevice?.releaseStream()
            coreDeviceRuledOut = e.description
            chosen = nil
            do {
                return try await op(try await resolve())
            } catch {
                throw ToolError("\(e.description) \(error)")
            }
        }
    }

    public func status() async -> [String: JSONValue] {
        do {
            var s = try await resolve().status()
            if let choiceNote { s["choice"] = .string(choiceNote) }
            return s
        } catch {
            return ["backend": "none", "error": .string(String(describing: error))]
        }
    }

    public func capture() async throws -> Capture {
        let driver: PhoneDriver
        do {
            driver = try await resolve()
        } catch {
            // No way to control the phone, but the screen can still be seen: Device Hub's
            // screenshot needs no input service, then the USB picture.
            if let cd = coreDevice, let c = try? await cd.capture() { return c }
            do {
                return try await usbCapture()
            } catch let usbError {
                throw ToolError("\(error) Seeing the screen over USB didn't work either: \(usbError)")
            }
        }
        do {
            return try await driver.capture()
        } catch {
            if let c = try? await usbCapture() { return c }
            throw error
        }
    }
    public func tap(at p: Point, count: Int) async throws { try await with { try await $0.tap(at: p, count: count) } }
    public func longPress(at p: Point, duration: Double) async throws { try await with { try await $0.longPress(at: p, duration: duration) } }
    public func drag(from a: Point, to b: Point, duration: Double, hold: Double) async throws {
        try await with { try await $0.drag(from: a, to: b, duration: duration, hold: hold) }
    }
    public func scrollDrag(from a: Point, to b: Point) async throws {
        try await with { try await $0.scrollDrag(from: a, to: b) }
    }
    public func typeText(_ text: String) async throws { try await with { try await $0.typeText(text) } }
    public func press(_ key: NamedKey, modifiers: Modifiers) async throws { try await with { try await $0.press(key, modifiers: modifiers) } }
    public func pressCharacter(_ c: Character, modifiers: Modifiers) async throws { try await with { try await $0.pressCharacter(c, modifiers: modifiers) } }
    public func goHome() async throws { try await with { try await $0.goHome() } }
    public func appSwitcher() async throws { try await with { try await $0.appSwitcher() } }
    public func spotlight() async throws { try await with { try await $0.spotlight() } }
    public func controlCenter() async throws { try await with { try await $0.controlCenter() } }
    public func launch(bundleId: String) async throws -> Bool { try await with { try await $0.launch(bundleId: bundleId) } }
}
