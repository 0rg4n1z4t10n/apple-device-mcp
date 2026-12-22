import CoreGraphics
import Foundation
import IPhoneKit
import MCPKit

/// Sidecar (an iPad as a second display for this Mac) through macOS's private SidecarCore
/// framework: SidecarDisplayManager lists the iPads it can reach and connects or disconnects them,
/// the way the Display menu does. The iPad has to be unlocked and near the Mac (or on its cable).
public enum Sidecar {
    public enum Transport: Int64 {
        case auto = 0, peerToPeer = 1, wired = 2, wifi = 3
    }

    public struct Device {
        public let name: String
        public let identifier: String?
        public let model: String?
        let object: NSObject
    }

    static func manager() throws -> NSObject {
        guard dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore", RTLD_LAZY) != nil else {
            throw ToolError("This Mac's SidecarCore framework couldn't be loaded, so Sidecar isn't available.")
        }
        guard let cls = NSClassFromString("SidecarDisplayManager") as? NSObject.Type,
              cls.responds(to: Selector(("sharedManager"))),
              let m = cls.perform(Selector(("sharedManager")))?.takeUnretainedValue() as? NSObject else {
            throw ToolError("SidecarCore has no SidecarDisplayManager on this macOS version.")
        }
        return m
    }

    static func string(_ o: NSObject, _ names: [String]) -> String? {
        for n in names where o.responds(to: Selector((n))) {
            if let v = o.perform(Selector((n)))?.takeUnretainedValue() {
                if let s = v as? String { return s }
                if let u = v as? NSUUID { return u.uuidString }
                if let d = v as? NSObject { return d.description }
            }
        }
        return nil
    }

    static func devices(_ selector: String) throws -> [Device] {
        let m = try manager()
        guard m.responds(to: Selector((selector))),
              let list = m.perform(Selector((selector)))?.takeUnretainedValue() as? [NSObject] else { return [] }
        return list.map {
            Device(name: string($0, ["name"]) ?? $0.description, identifier: string($0, ["identifier", "idsIdentifier", "uniqueIdentifier"]),
                   model: string($0, ["model", "deviceModel", "modelIdentifier"]), object: $0)
        }
    }

    /// iPads this Mac can use as a display now.
    public static func available() throws -> [Device] { try devices("devices") }

    /// iPads that are a display of this Mac right now.
    public static func connected() throws -> [Device] { try devices("connectedDevices") }

    public static func find(_ name: String?, in list: [Device]) throws -> Device {
        if let name, !name.isEmpty {
            func norm(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "‘", with: "'").replacingOccurrences(of: "’", with: "'") }
            if let d = list.first(where: { norm($0.name) == norm(name) || $0.identifier == name }) { return d }
            let partial = list.filter { norm($0.name).contains(norm(name)) }
            if partial.count == 1 { return partial[0] }
            throw ToolError("No Sidecar iPad matches '\(name)'. Available: \(list.map(\.name).joined(separator: ", ")).")
        }
        if list.count == 1 { return list[0] }
        if list.isEmpty {
            throw ToolError("No iPad is available for Sidecar. The iPad needs to be unlocked, signed in to the same Apple Account, with Wi-Fi and Bluetooth on and near this Mac, or on its cable.")
        }
        throw ToolError("Several iPads are available: \(list.map(\.name).joined(separator: ", ")). Pass ipad to pick one.")
    }

    private final class Done: @unchecked Sendable {
        var error: NSError?
        var finished = false
    }

    /// Runs one SidecarDisplayManager call that ends in a completion(NSError?) block.
    static func run(_ what: String, timeout: TimeInterval, _ call: (NSObject, AnyObject) throws -> Void) throws {
        let m = try manager()
        let done = Done()
        let sem = DispatchSemaphore(value: 0)
        // Kept by SidecarCore until it answers, so it is an escaping block object.
        let block: @convention(block) (NSError?) -> Void = { e in
            done.error = e
            done.finished = true
            sem.signal()
        }
        try call(m, unsafeBitCast(block, to: AnyObject.self))
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            throw ToolError("Sidecar didn't finish \(what) within \(Int(timeout)) s. The iPad may be locked or asleep; unlock it and try again, or use sidecar recover.")
        }
        if let e = done.error { throw ToolError(explain(e, what: what)) }
    }

    static func explain(_ e: NSError, what: String) -> String {
        let hint: String
        switch e.code {
        case -203: hint = "The iPad has Wi-Fi off or is locked or asleep. Unlock it."
        case -201: hint = "The iPad didn't answer in time; it is usually locked. Unlock it and try again."
        case -1010: hint = "The iPad is out of range or turned off."
        default: hint = ""
        }
        return "Sidecar couldn't \(what): \(e.localizedDescription) (\(e.domain) \(e.code)). \(hint)"
    }

    public static func connect(_ d: Device, transport: Transport, timeout: TimeInterval = 45) throws {
        try run("connect to \(d.name)", timeout: timeout) { m, block in
            if transport == .auto {
                let sel = Selector(("connectToDevice:completion:"))
                typealias Fn = @convention(c) (NSObject, Selector, NSObject, AnyObject) -> Void
                unsafeBitCast(m.method(for: sel), to: Fn.self)(m, sel, d.object, block)
                return
            }
            guard let cfgClass = NSClassFromString("SidecarDisplayConfig") as? NSObject.Type else {
                throw ToolError("This macOS has no SidecarDisplayConfig, so only transport auto works.")
            }
            let cfg = cfgClass.init()
            let setSel = Selector(("setTransport:"))
            typealias SetFn = @convention(c) (NSObject, Selector, Int64) -> Void
            unsafeBitCast(cfg.method(for: setSel), to: SetFn.self)(cfg, setSel, transport.rawValue)
            let sel = Selector(("connectToDevice:withConfig:completion:"))
            typealias Fn = @convention(c) (NSObject, Selector, NSObject, NSObject, AnyObject) -> Void
            unsafeBitCast(m.method(for: sel), to: Fn.self)(m, sel, d.object, cfg, block)
        }
    }

    public static func disconnect(_ d: Device, timeout: TimeInterval = 30) throws {
        try run("disconnect \(d.name)", timeout: timeout) { m, block in
            let sel = Selector(("disconnectFromDevice:completion:"))
            typealias Fn = @convention(c) (NSObject, Selector, NSObject, AnyObject) -> Void
            unsafeBitCast(m.method(for: sel), to: Fn.self)(m, sel, d.object, block)
        }
    }

    // MARK: The iPad's display on the Mac

    /// Sidecar displays report the model number 'iPad'.
    static let sidecarModel: UInt32 = 0x6950_6164

    public static func displays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.filter { CGDisplayModelNumber($0) == sidecarModel }
    }

    public static func describe(_ id: CGDirectDisplayID) -> JSONValue {
        let b = CGDisplayBounds(id)
        return ["displayID": .int(Int(id)), "x": .int(Int(b.origin.x)), "y": .int(Int(b.origin.y)),
                "width": .int(Int(b.width)), "height": .int(Int(b.height)), "mirrored": .bool(CGDisplayIsInMirrorSet(id) != 0)]
    }

    /// Puts the iPad's display left of, right of, above or below the Mac's main display.
    public static func arrange(_ id: CGDirectDisplayID, position: String) throws {
        let main = CGDisplayBounds(CGMainDisplayID())
        let pad = CGDisplayBounds(id)
        let x: Int32, y: Int32
        switch position.lowercased() {
        case "left": x = Int32(main.minX - pad.width); y = Int32(main.midY - pad.height / 2)
        case "right": x = Int32(main.maxX); y = Int32(main.midY - pad.height / 2)
        case "above", "top": x = Int32(main.midX - pad.width / 2); y = Int32(main.minY - pad.height)
        case "below", "bottom": x = Int32(main.midX - pad.width / 2); y = Int32(main.maxY)
        default: throw ToolError("position must be left, right, above or below.")
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { throw ToolError("macOS wouldn't change the display arrangement.") }
        CGConfigureDisplayOrigin(config, id, x, y)
        let r = CGCompleteDisplayConfiguration(config, .permanently)
        if r != .success { throw ToolError("macOS refused the display arrangement (CGError \(r.rawValue)).") }
    }
}
