import Foundation
import IPhoneKit
import MCPKit

/// The kind of Apple device, from what devicectl reports.
public enum DevicePlatform: String, Sendable, CaseIterable {
    case iOS = "iOS", iPadOS = "iPadOS", tvOS = "tvOS", watchOS = "watchOS", visionOS = "visionOS", homeView = "HomeView", macOS = "macOS", unknown

    public static func of(_ d: DeviceInfo) -> DevicePlatform {
        let p = (d.platform ?? "").lowercased()
        let t = (d.deviceType ?? "").lowercased()
        if t.contains("ipad") { return .iPadOS }
        if t.contains("iphone") || t.contains("ipod") { return .iOS }
        if t.contains("homeview") || t.contains("homehub") || t.contains("home") && !t.contains("homepod") { return .homeView }
        if t.contains("tv") { return .tvOS }
        if t.contains("watch") { return .watchOS }
        if t.contains("vision") || t.contains("reality") { return .visionOS }
        if t == "mac" { return .macOS }
        switch p {
        case "ios": return .iOS
        case "ipados": return .iPadOS
        case "tvos": return .tvOS
        case "watchos": return .watchOS
        case "xros", "visionos": return .visionOS
        case "macos": return .macOS
        case "homeos", "homeview": return .homeView
        default: return .unknown
        }
    }

    /// Touch-screen devices that the touch tools (tap, swipe) drive. HomeView has a touch screen
    /// too; it gets Device Hub input only (WebDriverAgent can't be installed on it).
    public var hasTouchScreen: Bool { self == .iOS || self == .iPadOS || self == .homeView }

    /// WebDriverAgent (XCTest) can be installed and run: iPhone and iPad for everything, Apple TV
    /// (its tvOS runner) for the element tree and alerts.
    public var canRunWebDriverAgent: Bool { self == .iOS || self == .iPadOS || self == .tvOS }
}

extension DeviceInfo {
    public var devicePlatform: DevicePlatform { DevicePlatform.of(self) }

    /// The major OS version, 0 when unknown.
    public var osMajor: Int { Int((osVersion ?? "").split(separator: ".").first ?? "") ?? 0 }

    public var isConnected: Bool {
        let s = (tunnelState ?? "").lowercased()
        return s == "connected"
    }
}

/// Picks devices across every platform, with a short cache so a burst of calls doesn't run
/// devicectl each time.
public final class DeviceRouter {
    public let devicectl: Devicectl
    public let simctl: Simctl?
    private let lock = NSLock()
    private var cache: (at: Date, devices: [DeviceInfo])?
    /// The simulators simctl last listed, kept when a later listing fails (CoreSimulator can be
    /// too busy to answer for a while), so a booted simulator doesn't vanish between calls.
    private var lastSimulators: [DeviceInfo] = []
    public var cacheSeconds: TimeInterval = 10

    /// Devices this server may reach, from APPLE_DEVICE_MCP_ALLOWED_DEVICES (comma-separated
    /// names, identifiers or UDIDs; for example a tunnel client limited to some devices). nil
    /// means every device.
    public var allowed: [String]?

    public init(devicectl: Devicectl, simctl: Simctl? = nil,
                allowed: [String]? = DeviceRouter.allowedFromEnvironment()) {
        self.devicectl = devicectl
        self.simctl = simctl
        self.allowed = allowed
    }

    public static func allowedFromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> [String]? {
        guard let raw = env["APPLE_DEVICE_MCP_ALLOWED_DEVICES"] else { return nil }
        let list = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return list.isEmpty ? nil : list
    }

    /// True when the device is on the allowed list (or there is no list).
    public func isAllowed(_ d: DeviceInfo) -> Bool {
        guard let allowed else { return true }
        let keys = [d.name, d.identifier, d.udid ?? ""].map { $0.lowercased() }.filter { !$0.isEmpty }
        return allowed.contains { keys.contains($0.lowercased()) }
    }

    /// True when a name or identifier a tool was given is on the allowed list (or there is none).
    public func isAllowed(name: String) -> Bool {
        guard let allowed else { return true }
        let n = name.lowercased()
        return allowed.contains { $0.lowercased() == n || n.contains($0.lowercased()) }
    }

    public var allowedDescription: String { (allowed ?? []).joined(separator: ", ") }

    /// Real devices Xcode pairs with, then booted simulators.
    public func devices(fresh: Bool = false) throws -> [DeviceInfo] {
        lock.lock()
        if !fresh, let c = cache, Date().timeIntervalSince(c.at) < cacheSeconds { lock.unlock(); return c.devices }
        lock.unlock()
        var sims: [DeviceInfo] = []
        if let simctl {
            if let fresh = simctl.bootedDevices() {
                sims = fresh
                lock.lock(); lastSimulators = fresh; lock.unlock()
            } else {
                lock.lock(); sims = lastSimulators; lock.unlock()
            }
        }
        var list: [DeviceInfo]
        do {
            list = try devicectl.listDevices()
        } catch {
            if sims.isEmpty { throw error }
            list = []
        }
        // devicectl (Xcode 27) lists simulators as well, booted or not. A booted one is reached
        // through simctl, so its simctl entry replaces devicectl's; the rest stay, marked as
        // simulators that aren't running.
        func same(_ a: DeviceInfo, _ b: DeviceInfo) -> Bool {
            let ids = [a.identifier, a.udid].compactMap { $0?.uppercased() }
            return ids.contains(b.identifier.uppercased()) || (b.udid.map { ids.contains($0.uppercased()) } ?? false)
        }
        list = list.map { d in sims.first { same(d, $0) } ?? d }
        list += sims.filter { s in !list.contains { same($0, s) } }
        // Real devices first, then running simulators, then the rest.
        list = list.filter { !$0.isSimulator } + list.filter { $0.isSimulator && $0.isConnected } + list.filter { $0.isSimulator && !$0.isConnected }
        list = list.filter(isAllowed)
        lock.lock(); cache = (Date(), list); lock.unlock()
        return list
    }

    public func resolve(_ query: String?) throws -> DeviceInfo {
        let d: DeviceInfo
        do {
            d = try Self.pick(devices(), query: query)
        } catch is NotFound {
            // A device may have just been connected or booted: look once more without the cache.
            d = try Self.pick(devices(fresh: true), query: query)
        }
        return connectIfNeeded(d)
    }

    private var warmedAt: [String: Date] = [:]

    /// A paired device whose developer link (tunnel) is down, like an idle Apple TV, gets it
    /// brought up by asking devicectl about it; at most once a minute per device.
    public func connectIfNeeded(_ d: DeviceInfo) -> DeviceInfo {
        guard !d.isSimulator, !d.isConnected, (d.pairingState ?? "paired") == "paired" else { return d }
        lock.lock()
        if let t = warmedAt[d.identifier], Date().timeIntervalSince(t) < 60 { lock.unlock(); return d }
        warmedAt[d.identifier] = Date()
        lock.unlock()
        devicectl.warmUp(device: d)
        if let fresh = try? devices(fresh: true), let again = fresh.first(where: { $0.identifier == d.identifier }) { return again }
        return d
    }

    /// An exact identifier, UDID or name, then a unique partial name; with no query, the only
    /// device, else the only connected one.
    public static func pick(_ devices: [DeviceInfo], query: String?) throws -> DeviceInfo {
        if let q = query?.trimmingCharacters(in: .whitespaces), !q.isEmpty {
            if let d = devices.first(where: { $0.identifier.caseInsensitiveCompare(q) == .orderedSame || ($0.udid ?? "").caseInsensitiveCompare(q) == .orderedSame }) { return d }
            let exact = devices.filter { $0.name.caseInsensitiveCompare(q) == .orderedSame }
            if exact.count == 1 { return exact[0] }
            let partial = devices.filter { $0.name.localizedCaseInsensitiveContains(q) }
            if partial.count == 1 { return partial[0] }
            let byKind = devices.filter { $0.devicePlatform.rawValue.caseInsensitiveCompare(q) == .orderedSame || ($0.deviceType ?? "").caseInsensitiveCompare(q) == .orderedSame }
            if byKind.count == 1 { return byKind[0] }
            if partial.count > 1 || exact.count > 1 || byKind.count > 1 {
                let many = (exact.count > 1 ? exact : partial.count > 1 ? partial : byKind)
                throw ToolError("More than one device matches '\(q)': \(many.map(\.name).joined(separator: ", ")). Use its identifier from list_devices.")
            }
            throw NotFound(query: q, known: devices.map(\.name))
        }
        if devices.count == 1 { return devices[0] }
        // With no device named, pick only when there is no doubt: the one real device paired
        // (a paired device whose link is down still counts, so a call meant for an idle Apple TV
        // never lands on a connected iPhone), else the one running simulator.
        let real = devices.filter { !$0.isSimulator }
        if real.count == 1 { return real[0] }
        if real.isEmpty {
            let running = devices.filter(\.isConnected)
            if running.count == 1 { return running[0] }
        }
        if devices.isEmpty {
            throw NotFound(query: nil, known: [])
        }
        throw ToolError("Several devices are paired with this Mac: \(devices.map { "\($0.name) (\($0.devicePlatform.rawValue))" }.joined(separator: ", ")). Pass 'device' to pick one.")
    }

    /// No CoreDevice device matched. An Apple TV can still be reached through the Remote protocol.
    public struct NotFound: Error, CustomStringConvertible {
        public let query: String?
        public let known: [String]
        public var description: String {
            let k = known.isEmpty ? "No device is paired with this Mac in Xcode (devicectl)." : "Devices paired with this Mac: \(known.joined(separator: ", "))."
            if let query { return "No device matches '\(query)'. \(k)" }
            return k + " Connect an iPhone or iPad by USB and trust this Mac, or pair an Apple TV, Apple Watch or Vision Pro in Xcode (Window > Devices and Simulators)."
        }
    }
}
