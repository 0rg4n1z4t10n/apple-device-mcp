import Foundation
import MCPKit
import XPC

/// Converts between XPC objects and JSON, so any CoreDevice (Device Hub) request can be written
/// and read as JSON by an agent.
///
/// JSON to XPC: strings, booleans, arrays and objects map directly; whole numbers become int64,
/// other numbers double. A one-key object picks another XPC type:
/// `{"$uint64": 5}`, `{"$int64": 5}`, `{"$double": 1}`, `{"$data": "<base64>"}`,
/// `{"$uuid": "..."}`, `{"$bool": true}`, `{"$string": "..."}`, `{"$null": true}`.
/// XPC to JSON uses the same forms for data, UUIDs and unsigned numbers, so a reply can be sent back.
public enum XPCJSON {
    public static func any(from v: JSONValue) -> Any {
        switch v {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return Int64(i)
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map { any(from: $0) } as [Any]
        case .object(let o):
            if o.count == 1, let first = o.first, first.key.hasPrefix("$") {
                let k = first.key, val = first.value
                switch k {
                case "$uint64": if let i = val.intValue, i >= 0 { return UInt64(i) }
                case "$int64": if let i = val.intValue { return Int64(i) }
                case "$double": if let d = val.doubleValue { return d }
                case "$data": if let s = val.stringValue, let d = Data(base64Encoded: s) { return d }
                case "$uuid": if let s = val.stringValue, let u = UUID(uuidString: s) { return u }
                case "$bool": if let b = val.boolValue { return b }
                case "$string": if let s = val.stringValue { return s }
                case "$null": return NSNull()
                default: break
                }
            }
            var d: [String: Any] = [:]
            for (k, val) in o { d[k] = any(from: val) }
            return d
        }
    }

    public static func xpc(from v: JSONValue) -> xpc_object_t { XPCBuild.object(any(from: v)) }

    /// XPC type objects, read from sample values (the XPC_TYPE_* C macros aren't all visible to Swift).
    enum Types {
        static let dictionary = xpc_get_type(xpc_dictionary_create_empty())
        static let array = xpc_get_type(xpc_array_create_empty())
        static let string = xpc_get_type(xpc_string_create(""))
        static let bool = xpc_get_type(xpc_bool_create(true))
        static let int64 = xpc_get_type(xpc_int64_create(0))
        static let uint64 = xpc_get_type(xpc_uint64_create(0))
        static let double = xpc_get_type(xpc_double_create(0))
        static let null = xpc_get_type(xpc_null_create())
        static let data = xpc_get_type(xpc_data_create(nil, 0))
        static let date = xpc_get_type(xpc_date_create(0))
        static let uuid: xpc_type_t = {
            var bytes = [UInt8](repeating: 0, count: 16)
            return xpc_get_type(xpc_uuid_create(&bytes))
        }()
    }

    public static func json(from o: xpc_object_t) -> JSONValue {
        let t = xpc_get_type(o)
        let XPC_TYPE_DICTIONARY = Types.dictionary, XPC_TYPE_ARRAY = Types.array, XPC_TYPE_STRING = Types.string
        let XPC_TYPE_BOOL = Types.bool, XPC_TYPE_INT64 = Types.int64, XPC_TYPE_UINT64 = Types.uint64
        let XPC_TYPE_DOUBLE = Types.double, XPC_TYPE_NULL = Types.null, XPC_TYPE_DATA = Types.data
        let XPC_TYPE_UUID = Types.uuid, XPC_TYPE_DATE = Types.date
        if t == XPC_TYPE_DICTIONARY {
            var out: [String: JSONValue] = [:]
            xpc_dictionary_apply(o) { key, value in
                out[String(cString: key)] = json(from: value)
                return true
            }
            return .object(out)
        }
        if t == XPC_TYPE_ARRAY {
            var out: [JSONValue] = []
            xpc_array_apply(o) { _, value in
                out.append(json(from: value))
                return true
            }
            return .array(out)
        }
        if t == XPC_TYPE_STRING { return .string(String(cString: xpc_string_get_string_ptr(o)!)) }
        if t == XPC_TYPE_BOOL { return .bool(xpc_bool_get_value(o)) }
        if t == XPC_TYPE_INT64 { return .int(Int(xpc_int64_get_value(o))) }
        if t == XPC_TYPE_UINT64 {
            let u = xpc_uint64_get_value(o)
            return u <= UInt64(Int.max) ? ["$uint64": .int(Int(u))] : ["$uint64": .string(String(u))]
        }
        if t == XPC_TYPE_DOUBLE { return .double(xpc_double_get_value(o)) }
        if t == XPC_TYPE_NULL { return .null }
        if t == XPC_TYPE_DATA {
            let n = xpc_data_get_length(o)
            guard n > 0, let p = xpc_data_get_bytes_ptr(o) else { return ["$data": ""] }
            return ["$data": .string(Data(bytes: p, count: n).base64EncodedString())]
        }
        if t == XPC_TYPE_UUID, let p = xpc_uuid_get_bytes(o) {
            let u = NSUUID(uuidBytes: p) as UUID
            return ["$uuid": .string(u.uuidString)]
        }
        if t == XPC_TYPE_DATE {
            let ns = xpc_date_get_value(o)
            let date = Date(timeIntervalSince1970: Double(ns) / 1_000_000_000)
            return ["$date": .string(ISO8601DateFormatter().string(from: date))]
        }
        if let d = xpc_dictionary_get_string(o, "XPCErrorDescription") {
            return ["$error": .string(String(cString: d))]
        }
        return ["$other": .string(String(cString: xpc_copy_description(o)))]
    }
}

/// Any request to Xcode's CoreDeviceService or to a feature service on a device: the layer under
/// `devicectl` and Device Hub. Used for the server's generic tools, so every CoreDevice action
/// and feature is reachable even when no dedicated tool exists for it.
public enum CoreDeviceRequests {
    public static var frameworkAvailable: Bool { CoreDevicePrivateAPI.shared != nil }

    /// Sends one action (for example `com.apple.coredevice.action.capturescreenshot`) to
    /// CoreDeviceService for a device and returns its `CoreDevice.output`.
    public static func action(_ action: String, deviceIdentifier: String, input: JSONValue, timeout: TimeInterval = 60) throws -> JSONValue {
        _ = try CoreDevicePrivateAPI.require()
        let queue = DispatchQueue(label: "apple-device-mcp.coredevice-action")
        let conn = xpc_connection_create("com.apple.CoreDevice.CoreDeviceService", queue)
        xpc_connection_set_event_handler(conn) { _ in }
        xpc_connection_resume(conn)
        defer { xpc_connection_cancel(conn) }
        let inputDict = (XPCJSON.any(from: input) as? [String: Any]) ?? [:]
        let message = XPCBuild.object(CoreDeviceAction.message(action: action, deviceIdentifier: deviceIdentifier, input: inputDict))
        let reply = try waitForReply(timeout: timeout) { xpc_connection_send_message_with_reply_sync(conn, message) }
        if let err = CoreDeviceServiceError.from(reply: reply) { throw ToolError(err.description) }
        if let out = xpc_dictionary_get_value(reply, "CoreDevice.output") { return XPCJSON.json(from: out) }
        return XPCJSON.json(from: reply)
    }

    /// Opens a service socket for a feature on the device (the way Device Hub reaches `dtuhidd`,
    /// `dtremotedisplayd` and the rest) and sends one message. With `expectReply` it waits for
    /// the device's answer; otherwise the message is sent as an event.
    public static func feature(_ feature: String, deviceIdentifier: String, message: JSONValue, expectReply: Bool, timeout: TimeInterval = 15) throws -> JSONValue {
        let socket = try CoreDeviceHIDSocket(deviceIdentifier: deviceIdentifier, feature: feature)
        defer { socket.close() }
        let msg = (XPCJSON.any(from: message) as? [String: Any]) ?? [:]
        if expectReply {
            return XPCJSON.json(from: try socket.request(msg, timeout: timeout))
        }
        try socket.send(msg)
        Thread.sleep(forTimeInterval: 0.2)
        return ["sent": true]
    }

    /// Presses a HID button (usage page and code) through the device's `remote.hid.button`
    /// feature: the Siri Remote's buttons on an Apple TV, hardware buttons elsewhere.
    public static func pressButton(deviceIdentifier: String, usagePage: UInt64, usageCode: UInt64, hold: Double) throws {
        let socket = try CoreDeviceHIDSocket(deviceIdentifier: deviceIdentifier, feature: CoreDeviceHIDWire.buttonFeature)
        defer { socket.close() }
        let b = CoreDeviceHIDWire.Button(usagePage: usagePage, usageCode: usageCode, hold: hold)
        try socket.send(CoreDeviceHIDWire.button(b, state: .down))
        Thread.sleep(forTimeInterval: max(0.02, min(hold, 5)))
        try socket.send(CoreDeviceHIDWire.button(b, state: .up))
        Thread.sleep(forTimeInterval: 0.1)
    }

    /// Types text through the device's keyboard (UniversalHID), as Device Hub does.
    public static func typeText(deviceIdentifier: String, text: String) throws -> Int {
        let socket = try CoreDeviceHIDSocket(deviceIdentifier: deviceIdentifier, feature: CoreDeviceHIDWire.universalFeature)
        defer { socket.close() }
        var typed = 0
        for c in text {
            guard let (usage, shift) = HIDKeyboard.usage(for: c) else { continue }
            for state in HIDKeyboard.pressSequence(usage, modifiers: shift ? [HIDKeyboard.leftShift] : []) {
                try socket.send(CoreDeviceHIDWire.uhidSend(report: CoreDeviceHIDWire.keyboardReport(pressed: state), serviceID: CoreDeviceHIDWire.keyboardServiceID))
                Thread.sleep(forTimeInterval: 0.02)
            }
            typed += 1
        }
        return typed
    }

    private final class Box: @unchecked Sendable { var value: xpc_object_t? }

    static func waitForReply(timeout: TimeInterval, _ op: @escaping () -> xpc_object_t) throws -> xpc_object_t {
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            box.value = op()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            throw ToolError("CoreDevice didn't answer within \(Int(timeout)) s.")
        }
        guard let r = box.value, XPCBuild.isDictionary(r) else {
            throw ToolError("CoreDeviceService didn't answer. Is Xcode installed (Xcode 27 for Device Hub services) and the device paired?")
        }
        return r
    }
}
