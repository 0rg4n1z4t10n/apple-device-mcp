import Darwin
import Foundation
import XPC

/// HID reports and messages for the CoreDevice developer services that Xcode 27's Device Hub
/// uses (`dtuhidd` on the phone, from the Xcode 27 Developer Disk Image). The wire format is plain
/// XPC dictionaries. Facts here come from the protocol notes of ipb (MIT, ipbtools/ipb) and
/// pymobiledevice3's documented message shapes; the code is our own.
public enum CoreDeviceHIDWire {
    public static let digitizerFeature = "com.apple.coredevice.feature.remote.hid.digitizer"
    public static let buttonFeature = "com.apple.coredevice.feature.remote.hid.button"
    public static let universalFeature = "com.apple.coredevice.feature.remote.universalhidservice"

    /// Built-in keyboard surface (UniversalHID service id).
    public static let keyboardServiceID: UInt64 = 0x200

    public enum DigitizerEvent: UInt64 { case start = 0, move = 1, end = 2 }
    public enum ButtonState: UInt64 { case down = 1, up = 2 }

    public struct Button: Equatable {
        public let usagePage: UInt64
        public let usageCode: UInt64
        public let hold: Double

        public static let home = Button(usagePage: 0x0C, usageCode: 0x40, hold: 0.08)
        /// The side button. It toggles: a lit screen locks, a dark one wakes to the Lock Screen.
        /// A short press: held much longer (0.4 s plus network delay) the phone takes it as a
        /// long press and opens Siri. The lock tool checks the result and presses once more,
        /// a little longer, if the first was too short to count.
        public static let side = Button(usagePage: 0x0C, usageCode: 0x30, hold: 0.12)
        public static let sideLonger = Button(usagePage: 0x0C, usageCode: 0x30, hold: 0.25)
        public static let volumeUp = Button(usagePage: 0x0C, usageCode: 0xE9, hold: 0.08)
        public static let volumeDown = Button(usagePage: 0x0C, usageCode: 0xEA, hold: 0.08)
        /// Apple vendor keyboard usage that opens the App Switcher.
        public static let appSwitcher = Button(usagePage: 0xFF01, usageCode: 0x10, hold: 0.08)
    }

    /// `{messageType, featureIdentifier, isBarrier, payload}`, as a JSON-like description used by tests.
    public static func envelope(messageType: String, feature: String, payload: [String: Any]) -> [String: Any] {
        ["messageType": messageType, "featureIdentifier": feature, "isBarrier": false, "payload": payload]
    }

    public static func digitizer(x: Double, y: Double, event: DigitizerEvent) -> [String: Any] {
        envelope(messageType: "IndigoDigitizerEvent", feature: digitizerFeature, payload: [
            "pointOne": ["x": clamp(x), "y": clamp(y)],
            "eventType": event.rawValue,
            "edge": UInt64(0),
            "target": UInt64(0),
        ])
    }

    public static func button(_ b: Button, state: ButtonState) -> [String: Any] {
        envelope(messageType: "IndigoButtonEvent", feature: buttonFeature, payload: [
            "usagePage": b.usagePage, "usageCode": b.usageCode, "state": state.rawValue,
        ])
    }

    public static func uhidSend(report: [UInt8], serviceID: UInt64) -> [String: Any] {
        envelope(messageType: "Request", feature: universalFeature, payload: [
            "send": ["_0": Data(report), "_1": serviceID],
        ])
    }

    /// The 39-byte keyboard report: report id 1, then a bitmap of pressed HID keyboard usages
    /// (bit u%8 of byte 1+u/8), then a 6-byte host timestamp and 2 reserved bytes.
    public static func keyboardReport(pressed: [UInt8], timestamp: UInt64 = mach_absolute_time()) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 39)
        bytes[0] = 0x01
        for u in pressed where u < 240 {
            bytes[1 + Int(u) / 8] |= 1 << (u % 8)
        }
        var t = timestamp & 0xFFFF_FFFF_FFFF
        for i in 0..<6 {
            bytes[31 + i] = UInt8(t & 0xFF)
            t >>= 8
        }
        return bytes
    }

    static func clamp(_ v: Double) -> Double { v.isNaN ? 0 : min(max(v, 0), 1) }
}

/// HID keyboard usages (page 7) for typing.
public enum HIDKeyboard {
    public static let leftShift: UInt8 = 0xE1
    public static let leftCommand: UInt8 = 0xE3

    /// The usage and Shift state that type `c` on a US layout, the iPhone's default for
    /// hardware keyboards.
    public static func usage(for c: Character) -> (usage: UInt8, shift: Bool)? {
        if let a = c.asciiValue {
            switch a {
            case 97...122: return (UInt8(0x04 + a - 97), false)          // a-z
            case 65...90: return (UInt8(0x04 + a - 65), true)            // A-Z
            case 49...57: return (UInt8(0x1E + a - 49), false)           // 1-9
            case 48: return (0x27, false)                                // 0
            default: break
            }
        }
        let table: [Character: (UInt8, Bool)] = [
            "!": (0x1E, true), "@": (0x1F, true), "#": (0x20, true), "$": (0x21, true), "%": (0x22, true),
            "^": (0x23, true), "&": (0x24, true), "*": (0x25, true), "(": (0x26, true), ")": (0x27, true),
            "\n": (0x28, false), "\t": (0x2B, false), " ": (0x2C, false),
            "-": (0x2D, false), "_": (0x2D, true), "=": (0x2E, false), "+": (0x2E, true),
            "[": (0x2F, false), "{": (0x2F, true), "]": (0x30, false), "}": (0x30, true),
            "\\": (0x31, false), "|": (0x31, true), ";": (0x33, false), ":": (0x33, true),
            "'": (0x34, false), "\"": (0x34, true), "`": (0x35, false), "~": (0x35, true),
            ",": (0x36, false), "<": (0x36, true), ".": (0x37, false), ">": (0x37, true),
            "/": (0x38, false), "?": (0x38, true),
        ]
        if let hit = table[c] { return (hit.0, hit.1) }
        if c == "\r\n" { return (0x28, false) }
        return nil
    }

    public static func usage(for key: NamedKey) -> UInt8 {
        switch key {
        case .return, .enter: return 0x28
        case .escape: return 0x29
        case .delete: return 0x2A
        case .tab: return 0x2B
        case .space: return 0x2C
        case .home: return 0x4A
        case .pageUp: return 0x4B
        case .forwardDelete: return 0x4C
        case .end: return 0x4D
        case .pageDown: return 0x4E
        case .right: return 0x4F
        case .left: return 0x50
        case .down: return 0x51
        case .up: return 0x52
        }
    }

    public static func modifierUsages(_ m: Modifiers) -> [UInt8] {
        var u: [UInt8] = []
        if m.contains(.control) { u.append(0xE0) }
        if m.contains(.shift) { u.append(0xE1) }
        if m.contains(.option) { u.append(0xE2) }
        if m.contains(.command) { u.append(0xE3) }
        return u
    }

    /// Keyboard states for one key press: modifiers down, key down, key up, modifiers up.
    public static func pressSequence(_ usage: UInt8, modifiers: [UInt8]) -> [[UInt8]] {
        if modifiers.isEmpty { return [[usage], []] }
        return [modifiers, modifiers + [usage], modifiers, []]
    }
}

// MARK: - XPC transport

/// Converts the JSON-like messages above into XPC objects.
enum XPCBuild {
    static let dictionaryType = xpc_get_type(xpc_dictionary_create_empty())

    /// Error events are dictionaries too in C, but carry the error type; replies are plain dictionaries.
    static func isDictionary(_ o: xpc_object_t) -> Bool { xpc_get_type(o) == dictionaryType }

    static func object(_ v: Any) -> xpc_object_t {
        switch v {
        case let d as [String: Any]:
            let o = xpc_dictionary_create_empty()
            for (k, val) in d { xpc_dictionary_set_value(o, k, object(val)) }
            return o
        case let s as String: return xpc_string_create(s)
        case let b as Bool: return xpc_bool_create(b)
        case let u as UInt64: return xpc_uint64_create(u)
        case let i as Int64: return xpc_int64_create(i)
        case let i as Int: return xpc_int64_create(Int64(i))
        case let d as Double: return xpc_double_create(d)
        case let data as Data:
            return data.withUnsafeBytes { buf in xpc_data_create(buf.baseAddress, buf.count) }
        case let u as UUID:
            var t = u.uuid
            return withUnsafeBytes(of: &t) { xpc_uuid_create($0.bindMemory(to: UInt8.self).baseAddress!) }
        case let a as [Any]:
            let arr = xpc_array_create_empty()
            for e in a { xpc_array_append_value(arr, object(e)) }
            return arr
        default:
            return xpc_null_create()
        }
    }
}

/// The private functions, looked up at run time so the server builds and runs on any Mac and
/// reports clearly when Xcode 27's CoreDevice isn't installed.
final class CoreDevicePrivateAPI {
    typealias AddBundle = @convention(c) (AnyObject) -> Void
    typealias InitServices = @convention(c) () -> Void
    typealias CreateRemote = @convention(c) (Int32, AnyObject, UInt64, UInt64) -> OpaquePointer?
    // The handler is kept by the connection, so it must be an escaping block: a non-escaping one
    // traps ("closure argument passed as @noescape to Objective-C has escaped").
    typealias Handler = @convention(block) (xpc_object_t) -> Void
    typealias SetHandler = @convention(c) (OpaquePointer, @escaping Handler) -> Void
    typealias Simple = @convention(c) (OpaquePointer) -> Void
    typealias Send = @convention(c) (OpaquePointer, xpc_object_t) -> Void
    typealias SendWithReply = @convention(c) (OpaquePointer, xpc_object_t) -> xpc_object_t?

    static let coreDeviceFramework = "/Library/Developer/PrivateFrameworks/CoreDevice.framework"

    let createRemote: CreateRemote
    let setHandler: SetHandler
    let activate: Simple
    let cancel: Simple
    let send: Send
    /// Only needed for request/reply services such as the picture stream's control channel.
    let sendWithReply: SendWithReply?

    private init(createRemote: CreateRemote, setHandler: SetHandler, activate: Simple, cancel: Simple, send: Send, sendWithReply: SendWithReply?) {
        self.createRemote = createRemote
        self.setHandler = setHandler
        self.activate = activate
        self.cancel = cancel
        self.send = send
        self.sendWithReply = sendWithReply
    }

    private static var loadError: String?

    /// Loaded once. Registers CoreDevice's XPC services in this process, as Xcode's tools do.
    static let shared: CoreDevicePrivateAPI? = {
        guard let cd = dlopen(coreDeviceFramework + "/CoreDevice", RTLD_NOW | RTLD_GLOBAL) else {
            loadError = "Xcode's CoreDevice framework isn't installed (\(coreDeviceFramework)). Install Xcode 27 and open it once."
            return nil
        }
        let rx = dlopen("/System/Library/PrivateFrameworks/RemoteXPC.framework/RemoteXPC", RTLD_NOW | RTLD_GLOBAL)
        let anyHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        func sym(_ name: String, _ handles: [UnsafeMutableRawPointer?]) -> UnsafeMutableRawPointer? {
            for h in handles + [anyHandle] {
                if let p = dlsym(h, name) { return p }
            }
            return nil
        }
        guard let addBundle = sym("_coredevice_xpc_add_bundle", [cd]),
              let initServices = sym("_coredevice_xpc_init_services", [cd]),
              let create = sym("xpc_remote_connection_create_with_connected_fd", [rx]),
              let setHandler = sym("xpc_remote_connection_set_event_handler", [rx]),
              let activate = sym("xpc_remote_connection_activate", [rx]),
              let cancel = sym("xpc_remote_connection_cancel", [rx]),
              let send = sym("xpc_remote_connection_send_message", [rx])
        else {
            loadError = "This Mac's CoreDevice or RemoteXPC is missing functions this server needs; Xcode 27 or later is required."
            return nil
        }
        if let bundle = Bundle(path: coreDeviceFramework) {
            unsafeBitCast(addBundle, to: AddBundle.self)(bundle)
        }
        unsafeBitCast(initServices, to: InitServices.self)()
        return CoreDevicePrivateAPI(createRemote: unsafeBitCast(create, to: CreateRemote.self),
                                    setHandler: unsafeBitCast(setHandler, to: SetHandler.self),
                                    activate: unsafeBitCast(activate, to: Simple.self),
                                    cancel: unsafeBitCast(cancel, to: Simple.self),
                                    send: unsafeBitCast(send, to: Send.self),
                                    sendWithReply: sym("xpc_remote_connection_send_message_with_reply_sync", [rx]).map { unsafeBitCast($0, to: SendWithReply.self) })
    }()

    static func require() throws -> CoreDevicePrivateAPI {
        if let api = shared { return api }
        throw ToolError(loadError ?? "Xcode 27's CoreDevice framework isn't available.")
    }
}

/// An error CoreDeviceService returned instead of a service socket.
public struct CoreDeviceServiceError: Error, CustomStringConvertible {
    public let domain: String
    public let code: Int64
    public let message: String
    public var tunnelNotConnected: Bool { domain == "com.apple.dt.CoreDeviceError" && code == 4000 }
    public var unsupported: Bool { code == 1001 }
    public var description: String { "\(message) (\(domain) \(code))" }

    /// The `CoreDevice.error` of a reply, if it carries one.
    static func from(reply: xpc_object_t) -> CoreDeviceServiceError? {
        guard let error = xpc_dictionary_get_dictionary(reply, "CoreDevice.error") else { return nil }
        var domain = "unknown", message = "CoreDevice refused the request"
        if let d = xpc_dictionary_get_string(error, "domain") { domain = String(cString: d) }
        let code = xpc_dictionary_get_int64(error, "code")
        if let info = xpc_dictionary_get_dictionary(error, "userInfo"),
           let s = xpc_dictionary_get_string(info, "NSLocalizedDescription") ?? xpc_dictionary_get_string(info, "NSDebugDescription") {
            message = String(cString: s)
        }
        return CoreDeviceServiceError(domain: domain, code: code, message: message)
    }
}

/// The host-style action envelope CoreDeviceService and the display service both take.
public enum CoreDeviceAction {
    public static func message(action: String, deviceIdentifier: String, input: [String: Any]) -> [String: Any] {
        [
            "CoreDevice.actionIdentifier": action,
            "CoreDevice.deviceIdentifier": deviceIdentifier,
            "CoreDevice.invocationIdentifier": UUID().uuidString,
            "CoreDevice.coreDeviceVersion": [
                "components": [UInt64(636), UInt64(3)] as [Any],
                "originalComponentsCount": Int64(2),
                "stringValue": "636.3",
            ] as [String: Any],
            "CoreDevice.CoreDeviceDDIProtocolVersion": Int64(1),
            "CoreDevice.input": input,
        ]
    }
}

/// One RemoteXPC connection to a device HID feature, opened through CoreDeviceService.
public final class CoreDeviceHIDSocket {
    public let deviceIdentifier: String
    public let feature: String
    private let api: CoreDevicePrivateAPI
    private let queue: DispatchQueue
    private var remote: OpaquePointer?
    /// Kept open for the life of the socket: CoreDeviceService may tie the socket to it.
    private var serviceConnection: xpc_connection_t?
    private let lock = NSLock()
    private var failure: String?

    public init(deviceIdentifier: String, feature: String) throws {
        self.api = try CoreDevicePrivateAPI.require()
        self.deviceIdentifier = deviceIdentifier
        self.feature = feature
        self.queue = DispatchQueue(label: "iphone-mcp.hid.\(feature)")
        try open()
    }

    deinit { close() }

    public var isBroken: Bool {
        lock.lock(); defer { lock.unlock() }
        return failure != nil || remote == nil
    }

    func open() throws {
        let conn = xpc_connection_create("com.apple.CoreDevice.CoreDeviceService", queue)
        xpc_connection_set_event_handler(conn) { _ in }
        xpc_connection_resume(conn)
        var keepConnection = false
        defer { if !keepConnection { xpc_connection_cancel(conn) } }

        let input = xpc_dictionary_create_empty()
        xpc_dictionary_set_string(input, "featureIdentifier", feature)
        let version = xpc_dictionary_create_empty()
        let components = xpc_array_create_empty()
        xpc_array_append_value(components, xpc_uint64_create(636))
        xpc_array_append_value(components, xpc_uint64_create(3))
        xpc_dictionary_set_value(version, "components", components)
        xpc_dictionary_set_int64(version, "originalComponentsCount", 2)
        xpc_dictionary_set_string(version, "stringValue", "636.3")

        let msg = xpc_dictionary_create_empty()
        xpc_dictionary_set_string(msg, "CoreDevice.actionIdentifier", "com.apple.coredevice.action.createservicesocket")
        xpc_dictionary_set_string(msg, "CoreDevice.deviceIdentifier", deviceIdentifier)
        xpc_dictionary_set_value(msg, "CoreDevice.coreDeviceVersion", version)
        xpc_dictionary_set_int64(msg, "CoreDevice.CoreDeviceDDIProtocolVersion", 1)
        xpc_dictionary_set_string(msg, "CoreDevice.invocationIdentifier", UUID().uuidString)
        xpc_dictionary_set_value(msg, "CoreDevice.input", input)

        let reply = xpc_connection_send_message_with_reply_sync(conn, msg)
        if !XPCBuild.isDictionary(reply) {
            throw ToolError("CoreDeviceService didn't answer. Is Xcode 27 installed and the phone paired?")
        }
        guard let output = xpc_dictionary_get_dictionary(reply, "CoreDevice.output") else {
            throw CoreDeviceServiceError.from(reply: reply)
                ?? CoreDeviceServiceError(domain: "unknown", code: 0, message: "CoreDeviceService refused the request")
        }
        let fd = xpc_dictionary_dup_fd(output, "fileDescriptor")
        guard fd >= 0 else { throw ToolError("CoreDeviceService returned no service socket.") }
        let flags = xpc_dictionary_get_uint64(output, "remoteXPCVersionFlags")
        guard let remote = api.createRemote(fd, queue, flags, 0) else {
            Darwin.close(fd)
            throw ToolError("Couldn't open the RemoteXPC connection to the phone.")
        }
        let handler: CoreDevicePrivateAPI.Handler = { [weak self] event in
            guard let self else { return }
            if !XPCBuild.isDictionary(event) {
                let d = xpc_dictionary_get_string(event, "XPCErrorDescription").map { String(cString: $0) } ?? "connection error"
                self.lock.lock()
                self.failure = d
                self.lock.unlock()
            }
        }
        api.setHandler(remote, handler)
        api.activate(remote)
        self.remote = remote
        self.serviceConnection = conn
        keepConnection = true
    }

    public func send(_ message: [String: Any]) throws {
        lock.lock()
        let remote = self.remote, failure = self.failure
        lock.unlock()
        if let failure { throw ToolError("The connection to the phone dropped: \(failure)") }
        guard let remote else { throw ToolError("The connection to the phone is closed.") }
        api.send(remote, XPCBuild.object(message))
    }

    /// Sends a message and waits for the phone's reply, giving up after `timeout` (a wedged
    /// daemon on the phone can otherwise hold the call forever).
    public func request(_ message: [String: Any], timeout: TimeInterval = 15) throws -> xpc_object_t {
        guard let sendWithReply = api.sendWithReply else {
            throw ToolError("This Mac's RemoteXPC can't send requests; Xcode 27 or later is required.")
        }
        lock.lock()
        let remote = self.remote, failure = self.failure
        lock.unlock()
        if let failure { throw ToolError("The connection to the phone dropped: \(failure)") }
        guard let remote else { throw ToolError("The connection to the phone is closed.") }
        let object = XPCBuild.object(message)
        let done = DispatchSemaphore(value: 0)
        let box = ReplyBox()
        DispatchQueue.global().async {
            box.reply = sendWithReply(remote, object)
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            throw ToolError("The phone didn't answer within \(Int(timeout)) s. If this keeps happening, restart the phone.")
        }
        guard let reply = box.reply, XPCBuild.isDictionary(reply) else {
            throw ToolError("The phone closed the connection instead of answering.")
        }
        return reply
    }

    private final class ReplyBox: @unchecked Sendable { var reply: xpc_object_t? }

    public func close() {
        lock.lock()
        let r = remote
        remote = nil
        let c = serviceConnection
        serviceConnection = nil
        lock.unlock()
        if let r { api.cancel(r) }
        if let c { xpc_connection_cancel(c) }
    }
}
