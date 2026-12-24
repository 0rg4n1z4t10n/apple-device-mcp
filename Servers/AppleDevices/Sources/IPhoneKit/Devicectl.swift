import Foundation
import MCPKit

public struct DeviceInfo: Equatable, Sendable {
    public var identifier: String
    public var name: String
    public var udid: String?
    public var platform: String?
    public var deviceType: String?
    public var model: String?
    public var osVersion: String?
    public var tunnelState: String?
    public var transport: String?
    public var pairingState: String?
    public var tunnelIPAddress: String?
    /// CoreDevice features the device offers (featureIdentifier strings), when devicectl lists them.
    public var capabilities: [String] = []
    /// A booted Simulator device (from simctl), not a real device.
    public var isSimulator = false

    public init(identifier: String, name: String, udid: String? = nil, platform: String? = nil, deviceType: String? = nil,
                model: String? = nil, osVersion: String? = nil, tunnelState: String? = nil, transport: String? = nil,
                pairingState: String? = nil, tunnelIPAddress: String? = nil, capabilities: [String] = [], isSimulator: Bool = false) {
        self.identifier = identifier
        self.name = name
        self.udid = udid
        self.platform = platform
        self.deviceType = deviceType
        self.model = model
        self.osVersion = osVersion
        self.tunnelState = tunnelState
        self.transport = transport
        self.pairingState = pairingState
        self.tunnelIPAddress = tunnelIPAddress
        self.capabilities = capabilities
        self.isSimulator = isSimulator
    }

    public var isPhoneOrPad: Bool {
        let p = (platform ?? "").lowercased()
        let t = (deviceType ?? "").lowercased()
        return p == "ios" || p == "ipados" || t == "iphone" || t == "ipad"
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["identifier": .string(identifier), "name": .string(name)]
        if let udid { o["udid"] = .string(udid) }
        if let platform { o["platform"] = .string(platform) }
        if let deviceType { o["deviceType"] = .string(deviceType) }
        if let model { o["model"] = .string(model) }
        if let osVersion { o["osVersion"] = .string(osVersion) }
        if let tunnelState { o["tunnelState"] = .string(tunnelState) }
        if let transport { o["transport"] = .string(transport) }
        if let pairingState { o["pairingState"] = .string(pairingState) }
        if let tunnelIPAddress { o["tunnelIPAddress"] = .string(tunnelIPAddress) }
        if isSimulator { o["simulator"] = true }
        return .object(o)
    }
}

public struct AppInfo: Equatable, Sendable {
    public var bundleIdentifier: String
    public var name: String?
    public var version: String?
    public var removable: Bool?

    public init(bundleIdentifier: String, name: String? = nil, version: String? = nil, removable: Bool? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.version = version
        self.removable = removable
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = ["bundleId": .string(bundleIdentifier)]
        if let name { o["name"] = .string(name) }
        if let version { o["version"] = .string(version) }
        return .object(o)
    }
}

/// Parses the JSON that `xcrun devicectl ... --json-output` writes.
public enum DevicectlParser {
    public static func devices(from data: Data) throws -> [DeviceInfo] {
        let root = try JSONValue.parse(data)
        guard let list = root["result"]?["devices"]?.arrayValue else {
            throw ToolError("devicectl returned no device list.")
        }
        return list.compactMap { d -> DeviceInfo? in
            let dp = d["deviceProperties"]
            let hp = d["hardwareProperties"]
            let cp = d["connectionProperties"]
            guard let identifier = d["identifier"]?.stringValue else { return nil }
            return DeviceInfo(
                identifier: identifier,
                name: dp?["name"]?.stringValue ?? hp?["marketingName"]?.stringValue ?? identifier,
                udid: hp?["udid"]?.stringValue,
                platform: hp?["platform"]?.stringValue,
                deviceType: hp?["deviceType"]?.stringValue,
                model: hp?["marketingName"]?.stringValue ?? hp?["productType"]?.stringValue,
                osVersion: dp?["osVersionNumber"]?.stringValue,
                tunnelState: cp?["tunnelState"]?.stringValue,
                transport: cp?["transportType"]?.stringValue,
                pairingState: cp?["pairingState"]?.stringValue,
                tunnelIPAddress: cp?["tunnelIPAddress"]?.stringValue,
                capabilities: (d["capabilities"]?.arrayValue ?? []).compactMap { $0["featureIdentifier"]?.stringValue },
                // Xcode 27's devicectl lists simulators too: they run on this Mac ("sameMachine")
                // and their hardware is "virtual".
                isSimulator: cp?["transportType"]?.stringValue == "sameMachine"
                    || hp?["reality"]?.stringValue == "virtual"
                    || d["simulator"]?.boolValue == true
            )
        }
    }

    public static func apps(from data: Data) throws -> [AppInfo] {
        let root = try JSONValue.parse(data)
        guard let list = root["result"]?["apps"]?.arrayValue else {
            throw ToolError("devicectl returned no app list.")
        }
        return list.compactMap { a -> AppInfo? in
            guard let bid = a["bundleIdentifier"]?.stringValue else { return nil }
            return AppInfo(bundleIdentifier: bid,
                           name: a["name"]?.stringValue,
                           version: a["version"]?.stringValue,
                           removable: a["removable"]?.boolValue)
        }
        .sorted { ($0.name ?? $0.bundleIdentifier).localizedCaseInsensitiveCompare($1.name ?? $1.bundleIdentifier) == .orderedAscending }
    }

    /// Picks the device the user means: an exact identifier, UDID or name match, or the only
    /// iPhone/iPad when none is named.
    public static func select(_ devices: [DeviceInfo], query: String?) throws -> DeviceInfo {
        if let q = query?.trimmingCharacters(in: .whitespaces), !q.isEmpty {
            if let d = devices.first(where: { $0.identifier == q || $0.udid == q }) { return d }
            let byName = devices.filter { $0.name.caseInsensitiveCompare(q) == .orderedSame }
            if byName.count == 1 { return byName[0] }
            let partial = devices.filter { $0.name.localizedCaseInsensitiveContains(q) }
            if partial.count == 1 { return partial[0] }
            if partial.count > 1 {
                throw ToolError("More than one device matches '\(q)': \(partial.map(\.name).joined(separator: ", ")).")
            }
            throw ToolError("No device matches '\(q)'. Known devices: \(devices.map(\.name).joined(separator: ", ")).")
        }
        let phones = devices.filter(\.isPhoneOrPad)
        if phones.count == 1 { return phones[0] }
        if phones.isEmpty {
            throw ToolError("No iPhone or iPad is paired with this Mac. Connect it by USB once, trust this Mac, and turn on Developer Mode.")
        }
        let connected = phones.filter { $0.tunnelState == "connected" }
        if connected.count == 1 { return connected[0] }
        throw ToolError("Several devices are paired: \(phones.map(\.name).joined(separator: ", ")). Pass 'device' to pick one.")
    }

    /// Finds an app by bundle id or display name.
    public static func findApp(_ apps: [AppInfo], query: String) -> AppInfo? {
        let q = query.trimmingCharacters(in: .whitespaces)
        if let a = apps.first(where: { $0.bundleIdentifier == q }) { return a }
        if let a = apps.first(where: { ($0.name ?? "").caseInsensitiveCompare(q) == .orderedSame }) { return a }
        let partial = apps.filter { ($0.name ?? "").localizedCaseInsensitiveContains(q) }
        return partial.count == 1 ? partial[0] : nil
    }
}

/// Runs a command and captures its output.
public protocol CommandRunner {
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String)
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval, input: Data?) throws -> (status: Int32, stdout: String, stderr: String)
}

public extension CommandRunner {
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval, input: Data?) throws -> (status: Int32, stdout: String, stderr: String) {
        try run(executable, arguments, timeout: timeout)
    }
}

public struct ProcessRunner: CommandRunner {
    public init() {}

    public func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String) {
        try run(executable, arguments, timeout: timeout, input: nil)
    }

    public func run(_ executable: String, _ arguments: [String], timeout: TimeInterval, input: Data?) throws -> (status: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let stdinPipe = input.map { _ in Pipe() }
        p.standardInput = stdinPipe ?? FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            throw ToolError("Couldn't run \(executable): \(error.localizedDescription)")
        }
        if let input, let stdinPipe {
            stdinPipe.fileHandleForWriting.write(input)
            try? stdinPipe.fileHandleForWriting.close()
        }
        // Drain pipes while waiting so a chatty process can't block on a full pipe.
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outData = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if p.isRunning {
            p.terminate()
            _ = group.wait(timeout: .now() + 2)
            throw ToolError("\(URL(fileURLWithPath: executable).lastPathComponent) \(arguments.first ?? "") timed out after \(Int(timeout))s.")
        }
        group.wait()
        return (p.terminationStatus,
                String(decoding: outData, as: UTF8.self),
                String(decoding: errData, as: UTF8.self))
    }
}

/// Thin wrapper over Xcode's `devicectl` (needs Xcode 15+ installed and the phone paired).
public final class Devicectl {
    public let runner: CommandRunner
    public let xcrun: String

    public init(runner: CommandRunner = ProcessRunner(), xcrun: String = "/usr/bin/xcrun") {
        self.runner = runner
        self.xcrun = xcrun
    }

    private func runPlain(_ args: [String], timeout: TimeInterval = 60, input: Data? = nil) throws {
        let r = try runner.run(xcrun, ["devicectl"] + args, timeout: timeout, input: input)
        if r.status != 0 {
            let detail = (r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolError("devicectl \(args.prefix(3).joined(separator: " ")) failed: \(detail.prefix(800))")
        }
    }

    private func runOutput(_ args: [String], timeout: TimeInterval = 60) throws -> String {
        let r = try runner.run(xcrun, ["devicectl"] + args, timeout: timeout)
        if r.status != 0 {
            let detail = (r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ToolError("devicectl \(args.prefix(3).joined(separator: " ")) failed: \(detail.prefix(800))")
        }
        return r.stdout
    }

    /// What the phone's developer disk image offers (raw devicectl JSON). With `mount`, devicectl
    /// first mounts or updates Xcode's disk image on the phone, as Xcode does when it connects.
    public func ddiServices(device: DeviceInfo, mount: Bool) throws -> JSONValue {
        let data = try runJSON(["device", "info", "ddiServices", "--device", device.identifier,
                                mount ? "--auto-mount-ddis" : "--no-auto-mount-ddis", "--timeout", "90"], timeout: 120)
        return try JSONValue.parse(data)
    }

    /// Pairs the Mac with the phone; the phone asks its owner to Trust this Mac.
    public func pair(device: DeviceInfo) throws {
        try runPlain(["manage", "pair", "--device", device.identifier, "--timeout", "120"], timeout: 150)
    }

    /// Opens a web link or an app's deep link on the phone (Xcode 27's `process openURL`).
    public func openURL(_ url: String, device: DeviceInfo) throws {
        try runPlain(["device", "process", "openURL", "--device", device.identifier, url, "--activate", "--timeout", "30"], timeout: 40)
    }

    /// The text on the phone's clipboard (Xcode 27's `pasteboard paste`).
    public func pasteboardText(device: DeviceInfo) throws -> String {
        try runOutput(["device", "pasteboard", "paste", "--device", device.identifier, "--type", "public.utf8-plain-text", "--quiet", "--timeout", "30"], timeout: 40)
    }

    /// Runs any devicectl command and returns its exit status and output, for the server's
    /// generic `devicectl` tool. With `json`, devicectl also writes its JSON answer, returned parsed.
    public func runAny(_ args: [String], timeout: TimeInterval, input: Data? = nil, json: Bool) throws -> (status: Int32, stdout: String, stderr: String, json: JSONValue?) {
        guard json else {
            let r = try runner.run(xcrun, ["devicectl"] + args, timeout: timeout, input: input)
            return (r.status, r.stdout, r.stderr, nil)
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("apple-device-mcp-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let r = try runner.run(xcrun, ["devicectl"] + args + ["--json-output", tmp.path], timeout: timeout, input: input)
        let parsed = (try? Data(contentsOf: tmp)).flatMap { try? JSONValue.parse($0) }
        return (r.status, r.stdout, r.stderr, parsed)
    }

    /// `devicectl list devices` as devicectl wrote it.
    public func listDevicesRaw() throws -> JSONValue {
        try JSONValue.parse(runJSON(["list", "devices"], timeout: 30))
    }

    private func runJSON(_ args: [String], timeout: TimeInterval = 60) throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("iphone-mcp-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let r = try runner.run(xcrun, ["devicectl"] + args + ["--json-output", tmp.path], timeout: timeout)
        if r.status != 0 {
            let detail = (r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.contains("unable to find utility") || detail.contains("xcrun: error") {
                throw ToolError("Xcode's devicectl isn't available. Install Xcode 15 or later and run `sudo xcode-select -s /Applications/Xcode.app` once.")
            }
            throw ToolError("devicectl failed: \(detail.prefix(800))")
        }
        guard let data = try? Data(contentsOf: tmp) else { throw ToolError("devicectl wrote no output.") }
        return data
    }

    public func listDevices() throws -> [DeviceInfo] {
        try DevicectlParser.devices(from: runJSON(["list", "devices"], timeout: 60))
    }

    public func resolve(_ query: String?) throws -> DeviceInfo {
        try DevicectlParser.select(listDevices(), query: query)
    }

    public func listApps(device: DeviceInfo, includeAll: Bool = true) throws -> [AppInfo] {
        if includeAll {
            if let data = try? runJSON(["device", "info", "apps", "--device", device.identifier, "--include-all-apps"]) {
                return try DevicectlParser.apps(from: data)
            }
        }
        return try DevicectlParser.apps(from: runJSON(["device", "info", "apps", "--device", device.identifier]))
    }

    public func launch(bundleId: String, device: DeviceInfo, terminateExisting: Bool) throws {
        var args = ["device", "process", "launch", "--device", device.identifier]
        if terminateExisting { args.append("--terminate-existing") }
        args.append(bundleId)
        _ = try runJSON(args)
    }

    /// Wakes the CoreDevice tunnel, which drops when the phone has been idle.
    public func warmUp(device: DeviceInfo) {
        _ = try? runJSON(["device", "info", "details", "--device", device.identifier], timeout: 30)
    }

    /// `devicectl device capture screenshot` (Xcode 27 and later). Returns PNG data.
    public func screenshot(device: DeviceInfo) throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("iphone-mcp-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try runPlain(["device", "capture", "screenshot", "--device", device.identifier, "--destination", tmp.path], timeout: 30)
        } catch let e as ToolError {
            if e.message.contains("capture") && (e.message.contains("Unknown") || e.message.contains("unknown") || e.message.contains("Unexpected")) {
                throw ToolError("This Xcode's devicectl can't take screenshots; Xcode 27 or later is needed.")
            }
            throw e
        }
        guard let data = try? Data(contentsOf: tmp), !data.isEmpty else { throw ToolError("devicectl saved no screenshot.") }
        return data
    }

    /// Puts text on the phone's clipboard.
    public func copyToPasteboard(_ text: String, device: DeviceInfo) throws {
        try runPlain(["device", "pasteboard", "copy", "--device", device.identifier, "--timeout", "30"], timeout: 40, input: Data(text.utf8))
    }

    public func isLocked(device: DeviceInfo) -> Bool? {
        guard let data = try? runJSON(["device", "info", "lockState", "--device", device.identifier], timeout: 30),
              let root = try? JSONValue.parse(data), case let .object(o)? = root["result"] else { return nil }
        return DevicectlParser.lockState(o)
    }

    /// Developer Mode as devicectl's device details report it, when they do.
    public func developerMode(device: DeviceInfo) -> Bool? {
        guard let data = try? runJSON(["device", "info", "details", "--device", device.identifier], timeout: 60),
              let root = try? JSONValue.parse(data) else { return nil }
        return DevicectlParser.developerMode(root["result"] ?? root)
    }

    /// Quits a running app by bundle id. Returns false if it wasn't running.
    public func terminate(bundleId: String, device: DeviceInfo) throws -> Bool {
        // --include-all-apps lists the built-in apps (Clock, Safari, Settings) too.
        var apps = (try? DevicectlParser.appURLs(from: runJSON(["device", "info", "apps", "--device", device.identifier, "--include-all-apps"]))) ?? [:]
        if apps[bundleId] == nil {
            apps.merge(try DevicectlParser.appURLs(from: runJSON(["device", "info", "apps", "--device", device.identifier]))) { a, _ in a }
        }
        guard let appURL = apps[bundleId] else { throw ToolError("\(bundleId) isn't installed on \(device.name).") }
        let processes = try DevicectlParser.processes(from: runJSON(["device", "info", "processes", "--device", device.identifier]))
        guard let pid = DevicectlParser.pid(of: appURL, in: processes) else { return false }
        try runPlain(["device", "process", "terminate", "--device", device.identifier, "--pid", String(pid)])
        return true
    }
}

extension DevicectlParser {
    /// Finds developerModeStatus ("enabled"/"disabled") or a developerMode flag anywhere in the JSON.
    public static func developerMode(_ v: JSONValue) -> Bool? {
        switch v {
        case .object(let o):
            for (k, x) in o where k.lowercased().hasPrefix("developermode") {
                if let b = x.boolValue { return b }
                if let s = x.stringValue?.lowercased() { return s == "enabled" || s == "on" }
            }
            for x in o.values { if let r = developerMode(x) { return r } }
            return nil
        case .array(let a):
            for x in a { if let r = developerMode(x) { return r } }
            return nil
        default:
            return nil
        }
    }

    public static func lockState(_ o: [String: JSONValue]) -> Bool? {
        for (k, v) in o {
            let key = k.lowercased()
            if key == "islocked" || key == "locked" || key == "devicelocked" || key == "passcoderequired" { return v.boolValue }
            if key == "isunlocked" || key == "unlocked" { return v.boolValue.map { !$0 } }
        }
        return nil
    }

    /// bundle id -> app bundle URL, from `device info apps`.
    public static func appURLs(from data: Data) throws -> [String: String] {
        let root = try JSONValue.parse(data)
        var out: [String: String] = [:]
        for a in root["result"]?["apps"]?.arrayValue ?? [] {
            if let b = a["bundleIdentifier"]?.stringValue, let u = a["url"]?.stringValue { out[b] = u }
        }
        return out
    }

    /// (pid, executable URL) pairs, from `device info processes`.
    public static func processes(from data: Data) throws -> [(pid: Int, executable: String)] {
        let root = try JSONValue.parse(data)
        return (root["result"]?["runningProcesses"]?.arrayValue ?? []).compactMap { p in
            guard let pid = p["processIdentifier"]?.intValue, let exe = p["executable"]?.stringValue else { return nil }
            return (pid, exe)
        }
    }

    /// The process whose executable lives inside the app bundle.
    public static func pid(of appURL: String, in processes: [(pid: Int, executable: String)]) -> Int? {
        func norm(_ s: String) -> String {
            var t = s.replacingOccurrences(of: "file://", with: "").replacingOccurrences(of: "/private/var/", with: "/var/")
            if !t.hasSuffix("/") && t.hasSuffix(".app") { t += "/" }
            return t
        }
        let app = norm(appURL)
        return processes.first { norm($0.executable).hasPrefix(app) }?.pid
    }
}
