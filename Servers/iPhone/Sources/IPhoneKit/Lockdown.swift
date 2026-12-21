import CoreFoundation
import Darwin
import Foundation

/// Talks to the phone's lockdown service through macOS's own MobileDevice framework (what Finder
/// and Xcode use for a phone on a cable or paired over Wi-Fi). It works without Developer Mode,
/// so it can read and change a few settings on older iPhones too:
/// - AssistiveTouch (domain com.apple.Accessibility, key AssistiveTouchEnabledByiTunes), the
///   on-screen pointer a USB or Bluetooth mouse drives;
/// - Developer Mode status (com.apple.security.mac.amfi / DeveloperModeStatus), and revealing the
///   Developer Mode switch in Settings (service com.apple.amfi.lockdown, action 0).
/// Keys and actions as documented by pymobiledevice3; the code is our own. Experimental.
public final class Lockdown {
    typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    typealias CopyID = @convention(c) (OpaquePointer) -> Unmanaged<CFString>?
    typealias DeviceCall = @convention(c) (OpaquePointer) -> Int32
    typealias CopyValue = @convention(c) (OpaquePointer, CFString?, CFString?) -> Unmanaged<CFTypeRef>?
    typealias SetValue = @convention(c) (OpaquePointer, CFString?, CFString, CFTypeRef) -> Int32
    typealias StartService = @convention(c) (OpaquePointer, CFString, CFDictionary?, UnsafeMutablePointer<OpaquePointer?>) -> Int32
    typealias SendMessage = @convention(c) (OpaquePointer, CFPropertyList, CFPropertyListFormat) -> Int32
    typealias ReceiveMessage = @convention(c) (OpaquePointer, UnsafeMutablePointer<Unmanaged<CFPropertyList>?>, UnsafeMutablePointer<CFPropertyListFormat>?) -> Int32
    typealias Invalidate = @convention(c) (OpaquePointer) -> Void
    typealias Subscribe = @convention(c) (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void,
                                          UInt32, UInt32, UnsafeMutableRawPointer?, UnsafeMutablePointer<OpaquePointer?>) -> Int32

    static let path = "/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice"

    let createList: CreateList?
    let subscribe: Subscribe?
    let copyID: CopyID
    let connect, disconnect, isPaired, validatePairing, startSession, stopSession: DeviceCall
    let copyValue: CopyValue
    let setValue: SetValue
    let startService: StartService
    let send: SendMessage
    let receive: ReceiveMessage
    let invalidate: Invalidate

    public static let shared: Lockdown? = Lockdown()

    private init?() {
        guard let h = dlopen(Self.path, RTLD_NOW) else { return nil }
        func s<T>(_ name: String, _ t: T.Type) -> T? { dlsym(h, name).map { unsafeBitCast($0, to: t) } }
        guard let copyID = s("AMDeviceCopyDeviceIdentifier", CopyID.self),
              let connect = s("AMDeviceConnect", DeviceCall.self),
              let disconnect = s("AMDeviceDisconnect", DeviceCall.self),
              let isPaired = s("AMDeviceIsPaired", DeviceCall.self),
              let validatePairing = s("AMDeviceValidatePairing", DeviceCall.self),
              let startSession = s("AMDeviceStartSession", DeviceCall.self),
              let stopSession = s("AMDeviceStopSession", DeviceCall.self),
              let copyValue = s("AMDeviceCopyValue", CopyValue.self),
              let setValue = s("AMDeviceSetValue", SetValue.self),
              let startService = s("AMDeviceSecureStartService", StartService.self),
              let send = s("AMDServiceConnectionSendMessage", SendMessage.self),
              let receive = s("AMDServiceConnectionReceiveMessage", ReceiveMessage.self),
              let invalidate = s("AMDServiceConnectionInvalidate", Invalidate.self)
        else { return nil }
        self.createList = s("AMDCreateDeviceList", CreateList.self)
        self.subscribe = s("AMDeviceNotificationSubscribe", Subscribe.self)
        self.copyID = copyID
        self.connect = connect
        self.disconnect = disconnect
        self.isPaired = isPaired
        self.validatePairing = validatePairing
        self.startSession = startSession
        self.stopSession = stopSession
        self.copyValue = copyValue
        self.setValue = setValue
        self.startService = startService
        self.send = send
        self.receive = receive
        self.invalidate = invalidate
    }

    static func require() throws -> Lockdown {
        guard let l = shared else { throw ToolError("macOS's MobileDevice framework couldn't be loaded on this Mac.") }
        return l
    }

    public static func normalize(_ udid: String) -> String {
        udid.lowercased().replacingOccurrences(of: "-", with: "")
    }

    static func hex(_ code: Int32) -> String { String(format: "0x%08x", UInt32(bitPattern: code)) }

    private var keptList: CFArray?

    // Devices seen by the notification fallback.
    private static var seen: [OpaquePointer] = []
    private static let seenLock = NSLock()

    /// Phones MobileDevice can reach right now, as (UDID, device).
    func devices() -> [(String, OpaquePointer)] {
        var raw: [OpaquePointer] = []
        if let createList, let list = createList()?.takeRetainedValue() {
            keptList = list  // the devices stay valid while their list is alive
            for i in 0..<CFArrayGetCount(list) {
                if let p = CFArrayGetValueAtIndex(list, i) { raw.append(OpaquePointer(p)) }
            }
        } else if let subscribe {
            // Older MobileDevice: subscribe, let the run loop deliver the connected devices.
            let callback: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void = { info, _ in
                guard let info else { return }
                let device = info.load(as: OpaquePointer?.self)
                let message = info.load(fromByteOffset: MemoryLayout<OpaquePointer>.size, as: UInt32.self)
                if message == 1, let device {
                    Lockdown.seenLock.lock()
                    Lockdown.seen.append(device)
                    Lockdown.seenLock.unlock()
                }
            }
            var note: OpaquePointer?
            _ = subscribe(callback, 0, 0, nil, &note)
            CFRunLoopRunInMode(.defaultMode, 1.5, false)
            Self.seenLock.lock()
            raw = Self.seen
            Self.seenLock.unlock()
        }
        return raw.compactMap { d -> (String, OpaquePointer)? in
            guard let id = copyID(d)?.takeRetainedValue() else { return nil }
            return (id as String, d)
        }
    }

    func device(udid: String?) throws -> OpaquePointer {
        let all = devices()
        if let udid, let hit = all.first(where: { Self.normalize($0.0) == Self.normalize(udid) }) { return hit.1 }
        if udid == nil, all.count == 1 { return all[0].1 }
        throw ToolError("macOS's MobileDevice service doesn't see \(udid ?? "the iPhone") (it sees \(all.count) device\(all.count == 1 ? "" : "s")). Connect it with a cable and unlock it.")
    }

    /// Runs `body` in a lockdown session with the phone.
    func session<T>(udid: String?, _ body: (OpaquePointer) throws -> T) throws -> T {
        let d = try device(udid: udid)
        var rc = connect(d)
        guard rc == 0 else { throw ToolError("Couldn't connect to the iPhone's lockdown service (\(Self.hex(rc))).") }
        defer { _ = disconnect(d) }
        guard isPaired(d) != 0 else { throw ToolError("This Mac isn't paired with the iPhone. Unlock it and tap Trust when it asks.") }
        rc = validatePairing(d)
        guard rc == 0 else { throw ToolError("The pairing with the iPhone isn't valid any more (\(Self.hex(rc))). Reconnect it and tap Trust.") }
        rc = startSession(d)
        guard rc == 0 else { throw ToolError("Couldn't start a lockdown session (\(Self.hex(rc))). Unlock the iPhone and try again.") }
        defer { _ = stopSession(d) }
        return try body(d)
    }

    public func value(udid: String?, domain: String?, key: String) throws -> Any? {
        try session(udid: udid) { d in
            copyValue(d, domain.map { $0 as CFString }, key as CFString)?.takeRetainedValue()
        }
    }

    public func set(udid: String?, domain: String?, key: String, value: Any) throws {
        try session(udid: udid) { d in
            let rc = setValue(d, domain.map { $0 as CFString }, key as CFString, value as AnyObject)
            if rc != 0 { throw ToolError("The iPhone refused to change \(key) (\(Self.hex(rc))).") }
        }
    }

    public static let accessibilityDomain = "com.apple.Accessibility"
    public static let assistiveTouchKey = "AssistiveTouchEnabledByiTunes"
    public static let amfiDomain = "com.apple.security.mac.amfi"
    public static let developerModeKey = "DeveloperModeStatus"

    public func assistiveTouch(udid: String?) throws -> Bool? {
        try value(udid: udid, domain: Self.accessibilityDomain, key: Self.assistiveTouchKey) as? Bool
    }

    public func setAssistiveTouch(_ on: Bool, udid: String?) throws {
        try set(udid: udid, domain: Self.accessibilityDomain, key: Self.assistiveTouchKey, value: on)
    }

    public func developerMode(udid: String?) throws -> Bool? {
        try value(udid: udid, domain: Self.amfiDomain, key: Self.developerModeKey) as? Bool
    }

    /// Makes the Developer Mode switch appear in Settings > Privacy & Security (it is hidden until
    /// a developer tool asks). Turning it on is left to the phone's owner.
    public func revealDeveloperMode(udid: String?) throws -> String {
        try session(udid: udid) { d in
            var conn: OpaquePointer?
            let rc = startService(d, "com.apple.amfi.lockdown" as CFString, nil, &conn)
            guard rc == 0, let conn else { throw ToolError("The iPhone's Developer Mode service didn't start (\(Self.hex(rc))).") }
            defer { invalidate(conn) }
            let message = ["action": 0] as CFDictionary
            let sent = send(conn, message, .xmlFormat_v1_0)
            guard sent == 0 else { throw ToolError("Couldn't ask the iPhone to show Developer Mode (\(Self.hex(sent))).") }
            var reply: Unmanaged<CFPropertyList>?
            let got = receive(conn, &reply, nil)
            let answer = reply?.takeRetainedValue() as? [String: Any]
            if got != 0 { return "sent; no answer (\(Self.hex(got)))" }
            if let error = answer?["Error"] { return "the phone answered: \(error)" }
            return (answer?["success"] as? Bool) == true ? "shown" : "answered \(answer.map { "\($0)" } ?? "nothing")"
        }
    }
}
