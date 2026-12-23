import CoreGraphics
import Foundation
import IPhoneKit
import MCPKit
import Security

/// Remote Macs through their own Screen Sharing, signed in with an account stored in this Mac's
/// Keychain by `apple-device-mcp mac-login HOST`.
public final class RemoteMacs {
    private var sessions: [String: RFBClient] = [:]
    private var lastSize: [String: (Int, Int)] = [:]
    private let lock = NSLock()

    public init() {}

    static let keychainLabel = "apple-device-mcp Screen Sharing"

    public static func saveCredentials(host: String, user: String, password: String) throws {
        let base: [String: Any] = [kSecClass as String: kSecClassInternetPassword, kSecAttrServer as String: host,
                                   kSecAttrProtocol as String: kSecAttrProtocolVNC]
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecAttrAccount as String] = user
        item[kSecAttrLabel as String] = keychainLabel
        item[kSecValueData as String] = Data(password.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw ToolError("Couldn't save the sign-in to the Keychain (\(status)).")
        }
    }

    public static func credentials(host: String) throws -> RFBClient.Credentials {
        let q: [String: Any] = [kSecClass as String: kSecClassInternetPassword, kSecAttrServer as String: host,
                                kSecAttrProtocol as String: kSecAttrProtocolVNC, kSecReturnAttributes as String: true,
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess, let d = out as? [String: Any], let user = d[kSecAttrAccount as String] as? String,
              let data = d[kSecValueData as String] as? Data else {
            throw ToolError("No sign-in for \(host) in this Mac's Keychain. Run apple-device-mcp mac-login \(host) in Terminal once; it asks for that Mac's user name and password and keeps them in the Keychain.")
        }
        return .init(user: user, password: String(decoding: data, as: UTF8.self))
    }

    func session(_ host: String) throws -> RFBClient {
        lock.lock(); defer { lock.unlock() }
        if let s = sessions[host], s.isConnected { return s }
        let (h, port) = Self.split(host)
        let c = RFBClient(host: h, port: port)
        try c.connect(try Self.credentials(host: h))
        sessions[host] = c
        return c
    }

    public static func split(_ host: String) -> (String, UInt16) {
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            let h = String(host[host.index(after: host.startIndex)..<close])
            let rest = host[host.index(after: close)...]
            return (h, rest.hasPrefix(":") ? UInt16(rest.dropFirst()) ?? 5900 : 5900)
        }
        let parts = host.split(separator: ":")
        if parts.count == 2, let p = UInt16(parts[1]) { return (String(parts[0]), p) }
        return (host, 5900)
    }

    /// Runs one action, reconnecting once when the connection had dropped.
    func run<T>(_ host: String, _ body: (RFBClient) throws -> T) throws -> T {
        do {
            return try body(try session(host))
        } catch let e as ToolError where e.message.contains("closed the connection") || e.message.contains("dropped") || e.message.contains("Not connected") {
            lock.lock(); sessions[host] = nil; lock.unlock()
            return try body(try session(host))
        }
    }

    /// Screenshot pixels to the remote screen's own pixels.
    func toScreen(_ host: String, _ c: RFBClient, _ x: Double, _ y: Double) -> (Int, Int) {
        lock.lock(); let size = lastSize[host]; lock.unlock()
        guard let (w, h) = size, w > 0, h > 0 else { return (Int(x), Int(y)) }
        return (Int(x * Double(c.width) / Double(w)), Int(y * Double(c.height) / Double(h)))
    }

    func call(_ args: Args) throws -> ToolResult {
        guard let host = try args.string("host"), !host.isEmpty else { throw ToolError("Give host: the Mac's name or address.") }
        let action = (try args.string("action") ?? "screenshot").lowercased()
        switch action {
        case "status":
            let (h, port) = Self.split(host)
            let p = try RFBClient.probe(host: h, port: port)
            let names: [UInt8: String] = [30: "macOS account (supported)", 33: "macOS account, RSA-SRP (Apple's own clients)", 35: "Kerberos",
                                          36: "SRP", 2: "VNC password (never used here)"]
            let o: JSONValue = ["host": .string(host), "server": .string(p.version),
                                "signInMethods": .array(p.types.map { .string("\($0): \(names[$0] ?? "other")") }),
                                "signInSaved": .bool((try? Self.credentials(host: h)) != nil),
                                "note": "The remote Mac should run macOS 26.6.1, 27.2 or later, which fix Screen Sharing sign-in flaws."]
            return .text(o.jsonString(pretty: true))
        case "screenshot":
            let maxDim = try args.double("max_dimension") ?? 1600
            let (img, c) = try run(host) { c in (try c.screenshot(), c) }
            let scale = min(1, maxDim / Double(max(img.width, img.height)))
            let w = max(1, Int(Double(img.width) * scale)), h = max(1, Int(Double(img.height) * scale))
            guard let small = ImageCodec.resize(img, width: w, height: h) else { throw ToolError("Couldn't resize the picture.") }
            lock.lock(); lastSize[host] = (w, h); lock.unlock()
            let data = try ImageCodec.encode(small, format: .jpeg)
            return ToolResult(content: [.image(data: data, mimeType: "image/jpeg"),
                                        .text("\(c.name.isEmpty ? host : c.name): \(c.width)x\(c.height), shown at \(w)x\(h). Use these pixel coordinates for clicks.")])
        case "click", "double_click", "right_click":
            let x = try args.requireDouble("x"), y = try args.requireDouble("y")
            try run(host) { c in
                let (sx, sy) = toScreen(host, c, x, y)
                try c.click(sx, sy, button: action == "right_click" ? .right : .left, count: action == "double_click" ? 2 : 1)
            }
            return .text("\(action == "click" ? "Clicked" : action == "double_click" ? "Double-clicked" : "Right-clicked") at (\(Int(x)), \(Int(y))) on \(host).")
        case "drag":
            let fx = try args.requireDouble("x"), fy = try args.requireDouble("y")
            let tx = try args.requireDouble("to_x"), ty = try args.requireDouble("to_y")
            try run(host) { c in try c.drag(from: toScreen(host, c, fx, fy), to: toScreen(host, c, tx, ty)) }
            return .text("Dragged from (\(Int(fx)), \(Int(fy))) to (\(Int(tx)), \(Int(ty))) on \(host).")
        case "scroll":
            let dir = (try args.string("direction") ?? "down").lowercased()
            let clicks = try args.int("amount") ?? 5
            try run(host) { c in
                let (sx, sy) = toScreen(host, c, try args.double("x") ?? Double(c.width) / 2, try args.double("y") ?? Double(c.height) / 2)
                try c.scroll(sx, sy, direction: dir, clicks: clicks)
            }
            return .text("Scrolled \(dir) \(clicks) steps on \(host).")
        case "type":
            let text = try args.requireString("text")
            try run(host) { try $0.type(text) }
            return .text("Typed \(text.count) characters on \(host).")
        case "key":
            let key = try args.requireString("key")
            guard let k = Keysym.parse(key) else {
                throw ToolError("Unknown key \(key). Use a character or one of: \(Keysym.named.keys.sorted().joined(separator: ", ")).")
            }
            var mods: [UInt32] = []
            for m in (args.raw["modifiers"]?.arrayValue ?? []).compactMap(\.stringValue) {
                guard let v = Keysym.modifiers[m.lowercased()] else { throw ToolError("Unknown modifier \(m): use command, shift, option, control or fn.") }
                mods.append(v)
            }
            try run(host) { try $0.chord(mods + [k]) }
            return .text("Pressed \((mods.isEmpty ? "" : (args.raw["modifiers"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: "+") + "+") + key) on \(host).")
        case "clipboard":
            guard let text = try args.string("text") else { throw ToolError("Give text to put on that Mac's clipboard.") }
            try run(host) { try $0.setClipboard(text) }
            return .text("Put \(text.count) characters on \(host)'s clipboard (characters outside Latin-1 become ?).")
        case "disconnect":
            lock.lock(); sessions[host]?.close(); sessions[host] = nil; lock.unlock()
            return .text("Disconnected from \(host).")
        default:
            throw ToolError("action must be status, screenshot, click, double_click, right_click, drag, scroll, type, key, clipboard or disconnect.")
        }
    }
}
