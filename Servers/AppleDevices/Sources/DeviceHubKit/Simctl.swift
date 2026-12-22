import Foundation
import IPhoneKit
import MCPKit

/// Booted Simulator devices (iPhone, iPad, Apple TV, Apple Watch, Vision Pro), through Xcode's
/// `simctl`. They show up beside real devices, so an agent can work with a simulator the same way:
/// screenshots, apps, links, clipboard and recordings through simctl; touches, buttons and the
/// element tree through WebDriverAgent running in the simulator.
public final class Simctl {
    let runner: CommandRunner
    let xcrun: String

    public init(runner: CommandRunner = ProcessRunner(), xcrun: String = "/usr/bin/xcrun") {
        self.runner = runner
        self.xcrun = xcrun
    }

    func run(_ args: [String], timeout: TimeInterval = 60, input: Data? = nil) throws -> String {
        let r = try runner.run(xcrun, ["simctl"] + args, timeout: timeout, input: input)
        if r.status != 0 {
            let detail = (r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolError("simctl \(args.prefix(2).joined(separator: " ")) failed: \(detail.prefix(600))")
        }
        return r.stdout
    }

    /// Booted simulators; nil when simctl didn't answer (not installed, or CoreSimulator busy).
    public func bootedDevices() -> [DeviceInfo]? {
        // CoreSimulator can be slow to answer right after a simulator boots.
        guard let out = try? run(["list", "devices", "booted", "-j"], timeout: 90),
              let json = try? JSONValue.parse(out) else { return nil }
        return Self.devices(from: json)
    }

    public static func platform(runtime: String, deviceType: String) -> (platform: String, type: String)? {
        let r = runtime.lowercased(), t = deviceType.lowercased()
        if r.contains("ios") { return t.contains("ipad") ? ("iPadOS", "iPad") : ("iOS", "iPhone") }
        if r.contains("tvos") { return ("tvOS", "appleTV") }
        if r.contains("watchos") { return ("watchOS", "appleWatch") }
        if r.contains("xros") || r.contains("visionos") { return ("xrOS", "realityDevice") }
        return nil
    }

    /// Parses `simctl list devices booted -j`.
    public static func devices(from json: JSONValue) -> [DeviceInfo] {
        var out: [DeviceInfo] = []
        for (runtime, list) in json["devices"]?.objectValue ?? [:] {
            // com.apple.CoreSimulator.SimRuntime.iOS-27-0 -> iOS, 27.0
            let tail = runtime.components(separatedBy: ".").last ?? runtime
            let parts = tail.split(separator: "-")
            let version = parts.dropFirst().joined(separator: ".")
            for d in list.arrayValue ?? [] {
                guard let udid = d["udid"]?.stringValue, let name = d["name"]?.stringValue,
                      (d["state"]?.stringValue ?? "Booted") == "Booted" else { continue }
                let typeID = d["deviceTypeIdentifier"]?.stringValue ?? name
                guard let kind = Self.platform(runtime: tail, deviceType: typeID + " " + name) else { continue }
                out.append(DeviceInfo(identifier: udid, name: name, udid: udid, platform: kind.platform, deviceType: kind.type,
                                      model: name + " Simulator", osVersion: version.isEmpty ? nil : version,
                                      tunnelState: "connected", transport: "simulator", pairingState: "paired",
                                      isSimulator: true))
            }
        }
        return out.sorted { $0.name < $1.name }
    }

    /// A simulator with more than one screen (a foldable) makes `simctl io` ask which display;
    /// this reads the primary one's option from that answer, like "--display=1".
    public static func primaryDisplayOption(_ message: String) -> String? {
        guard message.contains("Cannot choose between") else { return nil }
        var first: String?
        for line in message.components(separatedBy: "\n") {
            guard let r = line.range(of: "--display=") else { continue }
            let opt = String(line[r.lowerBound...].prefix { !$0.isWhitespace })
            if first == nil { first = opt }
            if line.contains("(primary)") { return opt }
        }
        return first
    }

    /// Runs `simctl io UDID <rest>`, naming the primary display when the simulator has several.
    func io(_ udid: String, _ rest: [String], timeout: TimeInterval) throws {
        do {
            _ = try run(["io", udid] + rest, timeout: timeout)
        } catch let e as ToolError {
            guard let opt = Self.primaryDisplayOption(e.message) else { throw e }
            // The option belongs to the operation: `io UDID screenshot --display=N FILE`.
            _ = try run(["io", udid, rest[0], opt] + rest.dropFirst(), timeout: timeout)
        }
    }

    public func screenshot(_ udid: String) throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("apple-device-mcp-sim-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmp) }
        // A simulator that just booted can take over a minute for its first frame; try twice.
        do {
            try io(udid, ["screenshot", "--type=png", tmp.path], timeout: 90)
        } catch {
            try io(udid, ["screenshot", "--type=png", tmp.path], timeout: 120)
        }
        guard let data = try? Data(contentsOf: tmp), !data.isEmpty else { throw ToolError("simctl saved no screenshot.") }
        return data
    }

    /// Opens a link; CoreSimulator sometimes times out (ETIMEDOUT) while a simulator is busy.
    public func openURL(_ udid: String, _ url: String) throws {
        var last: Error?
        for attempt in 0..<3 {
            do { _ = try run(["openurl", udid, url], timeout: 90); return } catch let e as ToolError where e.message.contains("code=60") {
                last = e
                Thread.sleep(forTimeInterval: Double(attempt + 1) * 2)
            }
        }
        throw last ?? ToolError("simctl couldn't open \(url).")
    }
    public func launch(_ udid: String, _ bundleId: String) throws { _ = try run(["launch", udid, bundleId]) }
    /// Quits an app; an app that isn't running (ESRCH) counts as quit.
    public func terminate(_ udid: String, _ bundleId: String) throws {
        do {
            _ = try run(["terminate", udid, bundleId])
        } catch let e as ToolError where e.message.contains("code=3)") || e.message.contains("found nothing to terminate") {
            return
        }
    }

    /// The simulator's pasteboard can time out (ETIMEDOUT) right after boot or while an app
    /// starts; try a few times.
    func retrying<T>(_ op: () throws -> T) throws -> T {
        var last: Error?
        for attempt in 0..<3 {
            do { return try op() } catch {
                last = error
                Thread.sleep(forTimeInterval: Double(attempt + 1) * 1.5)
            }
        }
        throw last!
    }

    public func copy(_ udid: String, _ text: String) throws { try retrying { _ = try run(["pbcopy", udid], input: Data(text.utf8)) } }
    public func paste(_ udid: String) throws -> String { try retrying { try run(["pbpaste", udid]) } }

    /// Installed apps, from `simctl listapps` (a property list, converted to JSON with plutil).
    public func listApps(_ udid: String) throws -> [AppInfo] {
        let plist = try run(["listapps", udid])
        let r = try runner.run("/usr/bin/plutil", ["-convert", "json", "-o", "-", "-"], timeout: 30, input: Data(plist.utf8))
        guard r.status == 0, let json = try? JSONValue.parse(r.stdout) else {
            throw ToolError("Couldn't read simctl's app list: \(r.stderr.prefix(300))")
        }
        return Self.apps(from: json)
    }

    public static func apps(from json: JSONValue) -> [AppInfo] {
        (json.objectValue ?? [:]).map { bid, info in
            AppInfo(bundleIdentifier: bid,
                    name: info["CFBundleDisplayName"]?.stringValue ?? info["CFBundleName"]?.stringValue,
                    version: info["CFBundleShortVersionString"]?.stringValue,
                    removable: (info["ApplicationType"]?.stringValue).map { $0 == "User" })
        }
        .sorted { ($0.name ?? $0.bundleIdentifier).localizedCaseInsensitiveCompare($1.name ?? $1.bundleIdentifier) == .orderedAscending }
    }

    /// Records the screen for `seconds` to an .mp4 (simctl io recordVideo, stopped with Ctrl-C).
    /// The clock starts once simctl says the recording started, which can take a few seconds.
    /// Records the simulator's screen. simctl sometimes never starts recording on a simulator that
    /// is still settling (seen on visionOS), so a recording that saved nothing is tried once more.
    public func record(_ udid: String, seconds: Double, to path: String) throws {
        do {
            try recordOnce(udid, seconds: seconds, to: path)
        } catch {
            Thread.sleep(forTimeInterval: 2)
            try recordOnce(udid, seconds: seconds, to: path)
        }
    }

    func recordOnce(_ udid: String, seconds: Double, to path: String, display: String? = nil) throws {
        try? FileManager.default.removeItem(atPath: path)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: xcrun)
        p.arguments = ["simctl", "io", udid, "recordVideo"] + (display.map { [$0] } ?? []) + ["--codec=h264", "--force", path]
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        final class Started: @unchecked Sendable {
            let lock = NSLock()
            var text = ""
            var started: Bool { lock.lock(); defer { lock.unlock() }; return text.localizedCaseInsensitiveContains("recording started") }
            func add(_ d: Data) { lock.lock(); text += String(decoding: d, as: UTF8.self); lock.unlock() }
        }
        let started = Started()
        err.fileHandleForReading.readabilityHandler = { h in started.add(h.availableData) }
        try p.run()
        let startDeadline = Date().addingTimeInterval(40)
        while !started.started && p.isRunning && Date() < startDeadline { Thread.sleep(forTimeInterval: 0.1) }
        Thread.sleep(forTimeInterval: seconds)
        p.interrupt()
        let deadline = Date().addingTimeInterval(30)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning { p.terminate() }
        err.fileHandleForReading.readabilityHandler = nil
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        guard size > 0 else {
            if display == nil, let opt = Self.primaryDisplayOption(started.text) {
                return try recordOnce(udid, seconds: seconds, to: path, display: opt)
            }
            throw ToolError("simctl saved no recording. \(started.text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400))")
        }
    }

    /// Details about one simulator (simctl's own JSON for it).
    public func details(_ udid: String) throws -> JSONValue {
        let json = try JSONValue.parse(run(["list", "devices", "-j"], timeout: 30))
        for (runtime, list) in json["devices"]?.objectValue ?? [:] {
            for d in list.arrayValue ?? [] where d["udid"]?.stringValue == udid {
                var o = d.objectValue ?? [:]
                o["runtime"] = .string(runtime)
                return .object(o)
            }
        }
        throw ToolError("simctl doesn't know \(udid).")
    }
}
