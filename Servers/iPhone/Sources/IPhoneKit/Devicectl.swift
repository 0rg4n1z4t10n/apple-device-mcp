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
        return .object(o)
    }
}

public struct AppInfo: Equatable, Sendable {
    public var bundleIdentifier: String
    public var name: String?
    public var version: String?
    public var removable: Bool?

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
                tunnelIPAddress: cp?["tunnelIPAddress"]?.stringValue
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
}

public struct ProcessRunner: CommandRunner {
    public init() {}

    public func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            throw ToolError("Couldn't run \(executable): \(error.localizedDescription)")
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
    let runner: CommandRunner
    let xcrun: String

    public init(runner: CommandRunner = ProcessRunner(), xcrun: String = "/usr/bin/xcrun") {
        self.runner = runner
        self.xcrun = xcrun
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
        try DevicectlParser.devices(from: runJSON(["list", "devices"], timeout: 30))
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
}
