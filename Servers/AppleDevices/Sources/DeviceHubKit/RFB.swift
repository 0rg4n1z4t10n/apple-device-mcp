import Compression
import CommonCrypto
import CoreGraphics
import Darwin
import Foundation
import IPhoneKit
import MCPKit
import Security

/// A client for a Mac's own Screen Sharing server (screensharingd, RFB 3.889 on TCP 5900),
/// signed in with a macOS account (security type 30). The legacy VNC password is never used.
public final class RFBClient {
    public struct Credentials {
        public var user: String
        public var password: String
        public init(user: String, password: String) {
            self.user = user
            self.password = password
        }
    }

    public enum Button: UInt8 { case left = 1, middle = 2, right = 4 }

    public let host: String
    public let port: UInt16
    public private(set) var width = 0
    public private(set) var height = 0
    public private(set) var name = ""
    public private(set) var offeredSecurityTypes: [UInt8] = []
    public private(set) var serverVersion = ""
    public private(set) var clipboard: String?

    private var fd: Int32 = -1
    private var framebuffer: [UInt8] = []
    private var inflater: Inflater?
    private var buttons: UInt8 = 0
    private let lock = NSLock()

    public init(host: String, port: UInt16 = 5900) {
        self.host = host
        self.port = port
    }

    deinit { close() }

    public var isConnected: Bool { fd >= 0 }

    public func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
        inflater = nil
    }

    // MARK: Connecting

    /// Reads the server's version and the sign-in methods it offers, then hangs up.
    public static func probe(host: String, port: UInt16 = 5900, timeout: TimeInterval = 10) throws -> (version: String, types: [UInt8]) {
        let c = RFBClient(host: host, port: port)
        defer { c.close() }
        try c.open(timeout: timeout)
        try c.handshakeVersion()
        let types = try c.readSecurityTypes()
        return (c.serverVersion, types)
    }

    public func connect(_ creds: Credentials, timeout: TimeInterval = 15) throws {
        close()
        try open(timeout: timeout)
        try handshakeVersion()
        offeredSecurityTypes = try readSecurityTypes()
        guard offeredSecurityTypes.contains(30) else {
            close()
            throw ToolError("\(host) offers sign-in methods \(offeredSecurityTypes.map { String($0) }.joined(separator: ", ")), not the macOS account sign-in (30) this client speaks. Turn on Screen Sharing (or Remote Management) in its System Settings > General > Sharing.")
        }
        try write([30])
        try authenticateMacAccount(creds)
        let result = try readU32()
        if result != 0 {
            let reason = (try? readString()) ?? ""
            close()
            throw ToolError("\(host) refused the sign-in\(reason.isEmpty ? "" : ": \(reason)"). Check the user name and password with apple-device-mcp mac-login.")
        }
        try write([1])
        width = Int(try readU16())
        height = Int(try readU16())
        _ = try read(16)
        name = try readString()
        framebuffer = [UInt8](repeating: 0, count: width * height * 4)
        // 32 bits per pixel, depth 24, little-endian true colour: B, G, R, X in memory.
        var pf: [UInt8] = [0, 0, 0, 0, 32, 24, 0, 1]
        pf += Self.be16(255) + Self.be16(255) + Self.be16(255)
        pf += [16, 8, 0, 0, 0, 0]
        try write(pf)
        let encodings: [Int32] = [16, 1, 0, -223]
        var se: [UInt8] = [2, 0] + Self.be16(UInt16(encodings.count))
        for e in encodings { se += Self.be32(UInt32(bitPattern: e)) }
        try write(se)
        inflater = Inflater()
    }

    private func open(timeout: TimeInterval) throws {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: IPPROTO_TCP,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, String(port), &hints, &res)
        guard rc == 0, let first = res else {
            throw ToolError("Couldn't find \(host): \(String(cString: gai_strerror(rc))).")
        }
        defer { freeaddrinfo(res) }
        var lastError = "no address"
        var ai: UnsafeMutablePointer<addrinfo>? = first
        while let a = ai {
            let s = socket(a.pointee.ai_family, a.pointee.ai_socktype, a.pointee.ai_protocol)
            if s >= 0 {
                var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
                setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var one: Int32 = 1
                setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                if Darwin.connect(s, a.pointee.ai_addr, a.pointee.ai_addrlen) == 0 {
                    fd = s
                    return
                }
                lastError = String(cString: strerror(errno))
                Darwin.close(s)
            }
            ai = a.pointee.ai_next
        }
        throw ToolError("Couldn't reach Screen Sharing on \(host):\(port) (\(lastError)). Check that Screen Sharing is on and the Mac is awake.")
    }

    private func handshakeVersion() throws {
        let v = try read(12)
        serverVersion = String(decoding: v, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard serverVersion.hasPrefix("RFB ") else {
            throw ToolError("\(host):\(port) isn't a Screen Sharing (RFB) server.")
        }
        try write(Array("RFB 003.008\n".utf8))
    }

    private func readSecurityTypes() throws -> [UInt8] {
        let n = Int(try read(1)[0])
        if n == 0 {
            throw ToolError("\(host) refused the connection: \(try readString())")
        }
        return try read(n)
    }

    /// Security type 30: Diffie-Hellman, an MD5 of the shared secret as the AES-128 key, and the
    /// user name and password in 64-byte fields, encrypted with AES-128-ECB.
    private func authenticateMacAccount(_ creds: Credentials) throws {
        let generator = BigUInt(UInt64(try readU16()))
        let keyLength = Int(try readU16())
        let prime = BigUInt(bytes: try read(keyLength))
        let serverPublic = BigUInt(bytes: try read(keyLength))
        var randomBytes = [UInt8](repeating: 0, count: keyLength)
        guard SecRandomCopyBytes(kSecRandomDefault, keyLength, &randomBytes) == errSecSuccess else {
            throw ToolError("Couldn't make a random key.")
        }
        let privateKey = BigUInt(bytes: randomBytes) % prime
        let clientPublic = generator.power(privateKey, modulus: prime).bytes(length: keyLength)
        let secret = serverPublic.power(privateKey, modulus: prime).bytes(length: keyLength)
        var key = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        _ = secret.withUnsafeBytes { CC_MD5($0.baseAddress, CC_LONG(secret.count), &key) }
        var plain = [UInt8](repeating: 0, count: 128)
        _ = SecRandomCopyBytes(kSecRandomDefault, 128, &plain)
        let user = Array(creds.user.utf8.prefix(63)), pass = Array(creds.password.utf8.prefix(63))
        for (i, b) in user.enumerated() { plain[i] = b }
        plain[user.count] = 0
        for (i, b) in pass.enumerated() { plain[64 + i] = b }
        plain[64 + pass.count] = 0
        try write(try Self.aes128ECB(plain, key: key) + clientPublic)
    }

    static func aes128ECB(_ data: [UInt8], key: [UInt8]) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, data, data.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw ToolError("Couldn't encrypt the sign-in (\(status)).") }
        return Array(out.prefix(moved))
    }

    // MARK: Picture

    /// The whole screen, after asking the server for a full picture.
    public func screenshot(timeout: TimeInterval = 20) throws -> CGImage {
        lock.lock(); defer { lock.unlock() }
        try requestUpdate(incremental: false)
        let deadline = Date().addingTimeInterval(timeout)
        var covered = 0
        while covered < width * height {
            guard Date() < deadline else { break }
            covered += try readServerMessage()
        }
        guard covered > 0 else { throw ToolError("\(host) sent no picture within \(Int(timeout)) s.") }
        return try image()
    }

    func image() throws -> CGImage {
        let data = Data(framebuffer) as CFData
        guard let provider = CGDataProvider(data: data),
              let img = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ToolError("Couldn't build the picture.") }
        return img
    }

    private func requestUpdate(incremental: Bool) throws {
        try write([3, incremental ? 1 : 0] + Self.be16(0) + Self.be16(0) + Self.be16(UInt16(width)) + Self.be16(UInt16(height)))
    }

    /// Handles one message from the server. Returns how many pixels a picture update covered.
    private func readServerMessage() throws -> Int {
        let type = try read(1)[0]
        switch type {
        case 0:
            _ = try read(1)
            let count = Int(try readU16())
            var covered = 0
            for _ in 0..<count {
                let x = Int(try readU16()), y = Int(try readU16()), w = Int(try readU16()), h = Int(try readU16())
                let encoding = Int32(bitPattern: try readU32())
                switch encoding {
                case 0: try readRaw(x, y, w, h)
                case 1: try readCopyRect(x, y, w, h)
                case 16: try readZRLE(x, y, w, h)
                case -223:
                    width = w
                    height = h
                    framebuffer = [UInt8](repeating: 0, count: w * h * 4)
                    try requestUpdate(incremental: false)
                    continue
                default:
                    throw ToolError("\(host) sent a picture in encoding \(encoding), which this client didn't ask for.")
                }
                covered += w * h
            }
            return covered
        case 1:
            _ = try read(1)
            _ = try readU16()
            let n = Int(try readU16())
            _ = try read(n * 6)
            return 0
        case 2:
            return 0
        case 3:
            _ = try read(3)
            let n = Int(try readU32())
            clipboard = String(decoding: try read(n), as: UTF8.self)
            return 0
        default:
            throw ToolError("\(host) sent message type \(type), which this client doesn't know.")
        }
    }

    @inline(__always)
    private func put(_ x: Int, _ y: Int, _ p: (UInt8, UInt8, UInt8)) {
        guard x < width, y < height else { return }
        let o = (y * width + x) * 4
        framebuffer[o] = p.0
        framebuffer[o + 1] = p.1
        framebuffer[o + 2] = p.2
    }

    private func readRaw(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws {
        for row in 0..<h {
            let line = try read(w * 4)
            let yy = y + row
            guard yy < height else { continue }
            let n = min(w, width - x)
            guard n > 0 else { continue }
            let o = (yy * width + x) * 4
            framebuffer.replaceSubrange(o..<(o + n * 4), with: line[0..<(n * 4)])
        }
    }

    private func readCopyRect(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws {
        let sx = Int(try readU16()), sy = Int(try readU16())
        let copy = framebuffer
        for row in 0..<h where sy + row < height && y + row < height {
            let n = min(w, width - x, width - sx)
            guard n > 0 else { continue }
            let from = ((sy + row) * width + sx) * 4, to = ((y + row) * width + x) * 4
            framebuffer.replaceSubrange(to..<(to + n * 4), with: copy[from..<(from + n * 4)])
        }
    }

    private func readZRLE(_ x: Int, _ y: Int, _ w: Int, _ h: Int) throws {
        let length = Int(try readU32())
        guard let inflater else { throw ToolError("ZRLE before the stream was set up.") }
        var z = ZRLEReader(bytes: try inflater.inflate(try read(length)))
        for ty in stride(from: 0, to: h, by: 64) {
            for tx in stride(from: 0, to: w, by: 64) {
                let tw = min(64, w - tx), th = min(64, h - ty)
                try decodeTile(&z, x + tx, y + ty, tw, th)
            }
        }
    }

    private func decodeTile(_ z: inout ZRLEReader, _ x: Int, _ y: Int, _ w: Int, _ h: Int) throws {
        let sub = Int(try z.byte())
        switch sub {
        case 0:
            for j in 0..<h { for i in 0..<w { put(x + i, y + j, try z.cpixel()) } }
        case 1:
            let p = try z.cpixel()
            for j in 0..<h { for i in 0..<w { put(x + i, y + j, p) } }
        case 2...16:
            var palette: [(UInt8, UInt8, UInt8)] = []
            for _ in 0..<sub { palette.append(try z.cpixel()) }
            let bits = sub == 2 ? 1 : sub <= 4 ? 2 : 4
            for j in 0..<h {
                var byte: UInt8 = 0, left = 0
                for i in 0..<w {
                    if left == 0 { byte = try z.byte(); left = 8 }
                    left -= bits
                    let index = Int((byte >> UInt8(left)) & UInt8((1 << bits) - 1))
                    put(x + i, y + j, palette[min(index, palette.count - 1)])
                }
            }
        case 128, 130...255:
            var palette: [(UInt8, UInt8, UInt8)] = []
            if sub >= 130 { for _ in 0..<(sub - 128) { palette.append(try z.cpixel()) } }
            var i = 0
            while i < w * h {
                let p: (UInt8, UInt8, UInt8)
                var run = 1
                if sub == 128 {
                    p = try z.cpixel()
                    run = try runLength(&z)
                } else {
                    let index = Int(try z.byte())
                    p = palette[min(index & 0x7F, palette.count - 1)]
                    if index & 0x80 != 0 { run = try runLength(&z) }
                }
                for _ in 0..<run where i < w * h {
                    put(x + i % w, y + i / w, p)
                    i += 1
                }
            }
        default:
            throw ToolError("Unknown ZRLE tile type \(sub).")
        }
    }

    private func runLength(_ z: inout ZRLEReader) throws -> Int {
        var n = 1
        while true {
            let b = Int(try z.byte())
            n += b
            if b != 255 { return n }
        }
    }

    // MARK: Input

    public func move(_ x: Int, _ y: Int) throws { try pointer(x, y, buttons) }

    public func click(_ x: Int, _ y: Int, button: Button = .left, count: Int = 1) throws {
        lock.lock(); defer { lock.unlock() }
        try pointer(x, y, 0)
        for i in 0..<max(1, count) {
            if i > 0 { usleep(60_000) }
            try pointer(x, y, button.rawValue)
            usleep(40_000)
            try pointer(x, y, 0)
        }
    }

    public func drag(from a: (Int, Int), to b: (Int, Int), duration: Double = 0.4) throws {
        lock.lock(); defer { lock.unlock() }
        try pointer(a.0, a.1, 0)
        try pointer(a.0, a.1, Button.left.rawValue)
        let steps = max(8, Int(duration * 60))
        for s in 1...steps {
            let t = Double(s) / Double(steps)
            try pointer(a.0 + Int(Double(b.0 - a.0) * t), a.1 + Int(Double(b.1 - a.1) * t), Button.left.rawValue)
            usleep(useconds_t(duration / Double(steps) * 1_000_000))
        }
        try pointer(b.0, b.1, 0)
    }

    /// Scroll wheel clicks: up, down, left or right.
    public func scroll(_ x: Int, _ y: Int, direction: String, clicks: Int) throws {
        lock.lock(); defer { lock.unlock() }
        let bit: UInt8
        switch direction {
        case "up": bit = 8
        case "down": bit = 16
        case "left": bit = 32
        case "right": bit = 64
        default: throw ToolError("direction must be up, down, left or right.")
        }
        try pointer(x, y, 0)
        for _ in 0..<max(1, min(clicks, 100)) {
            try pointer(x, y, bit)
            try pointer(x, y, 0)
            usleep(15_000)
        }
    }

    private func pointer(_ x: Int, _ y: Int, _ mask: UInt8) throws {
        buttons = mask
        let cx = UInt16(max(0, min(x, width - 1))), cy = UInt16(max(0, min(y, height - 1)))
        try write([5, mask] + Self.be16(cx) + Self.be16(cy))
    }

    public func key(_ keysym: UInt32, down: Bool) throws {
        try write([4, down ? 1 : 0, 0, 0] + Self.be32(keysym))
    }

    /// Presses keys together: modifiers first, released in reverse order.
    public func chord(_ keysyms: [UInt32]) throws {
        lock.lock(); defer { lock.unlock() }
        for k in keysyms { try key(k, down: true) }
        usleep(30_000)
        for k in keysyms.reversed() { try key(k, down: false) }
    }

    public func type(_ text: String) throws {
        lock.lock(); defer { lock.unlock() }
        for ch in text {
            for k in Keysym.forCharacter(ch) {
                try key(k, down: true)
                try key(k, down: false)
            }
            usleep(8_000)
        }
    }

    public func setClipboard(_ text: String) throws {
        lock.lock(); defer { lock.unlock() }
        let bytes = Array(text.unicodeScalars.map { $0.value < 256 ? UInt8($0.value) : UInt8(ascii: "?") })
        try write([6, 0, 0, 0] + Self.be32(UInt32(bytes.count)) + bytes)
    }

    // MARK: Socket

    private func write(_ bytes: [UInt8]) throws {
        guard fd >= 0 else { throw ToolError("Not connected to \(host).") }
        var off = 0
        while off < bytes.count {
            let n = bytes[off...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 {
                close()
                throw ToolError("The connection to \(host) dropped while sending.")
            }
            off += n
        }
    }

    private func read(_ count: Int) throws -> [UInt8] {
        guard fd >= 0 else { throw ToolError("Not connected to \(host).") }
        var out = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            let n = out[off...].withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 {
                close()
                throw ToolError(n == 0 ? "\(host) closed the connection." : "Timed out waiting for \(host).")
            }
            off += n
        }
        return out
    }

    private func readU16() throws -> UInt16 { let b = try read(2); return UInt16(b[0]) << 8 | UInt16(b[1]) }
    private func readU32() throws -> UInt32 { let b = try read(4); return b.reduce(0) { $0 << 8 | UInt32($1) } }
    private func readString() throws -> String { String(decoding: try read(Int(try readU32())), as: UTF8.self) }
    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
}

/// The zlib stream ZRLE rectangles share for the whole connection.
final class Inflater {
    private var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
                                            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil)
    private var started = false
    private var headerLeft = 2

    init() {
        started = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
    }

    deinit { if started { compression_stream_destroy(&stream) } }

    /// Compression's ZLIB decoder reads raw DEFLATE, so the stream's 2-byte zlib header is skipped.
    func inflate(_ input: [UInt8]) throws -> [UInt8] {
        guard started else { throw ToolError("Couldn't start the decompressor.") }
        var data = input
        if headerLeft > 0 {
            let skip = min(headerLeft, data.count)
            data.removeFirst(skip)
            headerLeft -= skip
        }
        var out: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 1 << 18)
        try data.withUnsafeBufferPointer { src in
            stream.src_ptr = src.baseAddress ?? UnsafePointer<UInt8>(bitPattern: 1)!
            stream.src_size = src.count
            repeat {
                let produced: Int = try buffer.withUnsafeMutableBufferPointer { dst in
                    stream.dst_ptr = dst.baseAddress!
                    stream.dst_size = dst.count
                    let status = compression_stream_process(&stream, 0)
                    guard status != COMPRESSION_STATUS_ERROR else { throw ToolError("The picture data didn't decompress.") }
                    return dst.count - stream.dst_size
                }
                out += buffer[0..<produced]
                if produced < buffer.count { break }
            } while true
        }
        return out
    }
}

struct ZRLEReader {
    let bytes: [UInt8]
    var at = 0
    init(bytes: [UInt8]) { self.bytes = bytes }
    mutating func byte() throws -> UInt8 {
        guard at < bytes.count else { throw ToolError("The picture data ended early.") }
        defer { at += 1 }
        return bytes[at]
    }
    mutating func cpixel() throws -> (UInt8, UInt8, UInt8) {
        guard at + 3 <= bytes.count else { throw ToolError("The picture data ended early.") }
        defer { at += 3 }
        return (bytes[at], bytes[at + 1], bytes[at + 2])
    }
}

/// X11 keysyms, which RFB uses for keys.
public enum Keysym {
    public static let named: [String: UInt32] = [
        "return": 0xFF0D, "enter": 0xFF0D, "tab": 0xFF09, "space": 0x20, "delete": 0xFF08, "backspace": 0xFF08,
        "forward_delete": 0xFFFF, "escape": 0xFF1B, "left": 0xFF51, "up": 0xFF52, "right": 0xFF53, "down": 0xFF54,
        "home": 0xFF50, "end": 0xFF57, "page_up": 0xFF55, "page_down": 0xFF56,
        "f1": 0xFFBE, "f2": 0xFFBF, "f3": 0xFFC0, "f4": 0xFFC1, "f5": 0xFFC2, "f6": 0xFFC3,
        "f7": 0xFFC4, "f8": 0xFFC5, "f9": 0xFFC6, "f10": 0xFFC7, "f11": 0xFFC8, "f12": 0xFFC9,
    ]
    // Screen Sharing takes Super as Command and Alt as Option.
    public static let modifiers: [String: UInt32] = [
        "command": 0xFFEB, "cmd": 0xFFEB, "shift": 0xFFE1, "control": 0xFFE3, "ctrl": 0xFFE3,
        "option": 0xFFE9, "alt": 0xFFE9, "fn": 0xFFED,
    ]

    public static func forCharacter(_ c: Character) -> [UInt32] {
        if c == "\n" || c == "\r" { return [0xFF0D] }
        if c == "\t" { return [0xFF09] }
        return c.unicodeScalars.map { s in
            let v = s.value
            if (0x20...0x7E).contains(v) || (0xA0...0xFF).contains(v) { return v }
            return 0x0100_0000 | v
        }
    }

    public static func parse(_ key: String) -> UInt32? {
        let k = key.lowercased()
        if let v = named[k] ?? modifiers[k] { return v }
        if key.count == 1, let c = key.first { return forCharacter(c).first }
        return nil
    }
}

/// Just enough unsigned big-integer arithmetic for Diffie-Hellman with the server's prime.
struct BigUInt: Equatable {
    var limbs: [UInt32]

    init(_ v: UInt64) {
        limbs = [UInt32(v & 0xFFFF_FFFF), UInt32(v >> 32)]
        normalize()
    }

    init(bytes: [UInt8]) {
        limbs = []
        var i = bytes.count
        while i > 0 {
            var w: UInt32 = 0
            for j in max(0, i - 4)..<i { w = w << 8 | UInt32(bytes[j]) }
            limbs.append(w)
            i -= 4
        }
        normalize()
    }

    private mutating func normalize() {
        while limbs.count > 1, limbs.last == 0 { limbs.removeLast() }
        if limbs.isEmpty { limbs = [0] }
    }

    var isZero: Bool { limbs.count == 1 && limbs[0] == 0 }

    func bytes(length: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: length)
        for (i, w) in limbs.enumerated() {
            for b in 0..<4 {
                let pos = length - 1 - (i * 4 + b)
                if pos >= 0 { out[pos] = UInt8((w >> (8 * UInt32(b))) & 0xFF) }
            }
        }
        return out
    }

    var bitWidth: Int {
        guard let top = limbs.last, !isZero else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let l = i / 32
        guard l < limbs.count else { return false }
        return (limbs[l] >> UInt32(i % 32)) & 1 == 1
    }

    static func < (a: BigUInt, b: BigUInt) -> Bool {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) where a.limbs[i] != b.limbs[i] {
            return a.limbs[i] < b.limbs[i]
        }
        return false
    }

    static func - (a: BigUInt, b: BigUInt) -> BigUInt {
        var out = a.limbs
        var borrow: Int64 = 0
        for i in 0..<out.count {
            var d = Int64(out[i]) - borrow - (i < b.limbs.count ? Int64(b.limbs[i]) : 0)
            borrow = 0
            if d < 0 { d += 1 << 32; borrow = 1 }
            out[i] = UInt32(d)
        }
        var r = BigUInt(0)
        r.limbs = out
        r.normalize()
        return r
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        var out = [UInt64](repeating: 0, count: a.limbs.count + b.limbs.count + 1)
        for (i, x) in a.limbs.enumerated() {
            var carry: UInt64 = 0
            for (j, y) in b.limbs.enumerated() {
                let t = out[i + j] + UInt64(x) * UInt64(y) + carry
                out[i + j] = t & 0xFFFF_FFFF
                carry = t >> 32
            }
            var k = i + b.limbs.count
            while carry > 0 {
                let t = out[k] + carry
                out[k] = t & 0xFFFF_FFFF
                carry = t >> 32
                k += 1
            }
        }
        var r = BigUInt(0)
        r.limbs = out.map { UInt32($0) }
        r.normalize()
        return r
    }

    /// a mod m (Knuth's algorithm D, remainder only).
    static func % (a: BigUInt, m: BigUInt) -> BigUInt {
        if a < m { return a }
        let n = m.limbs.count
        if n == 1 {
            let d = UInt64(m.limbs[0])
            var r: UInt64 = 0
            for w in a.limbs.reversed() { r = ((r << 32) | UInt64(w)) % d }
            return BigUInt(r)
        }
        let shift = UInt32(m.limbs[n - 1].leadingZeroBitCount)
        func shifted(_ x: [UInt32], extra: Bool) -> [UInt32] {
            var out = [UInt32](repeating: 0, count: x.count + (extra ? 1 : 0))
            var carry: UInt32 = 0
            for i in 0..<x.count {
                out[i] = shift == 0 ? x[i] : (x[i] << shift) | carry
                carry = shift == 0 ? 0 : x[i] >> (32 - shift)
            }
            if extra { out[x.count] = carry }
            return out
        }
        let v = shifted(m.limbs, extra: false)
        var u = shifted(a.limbs, extra: true)
        let vTop = UInt64(v[n - 1]), vNext = UInt64(v[n - 2])
        for j in stride(from: u.count - n - 1, through: 0, by: -1) {
            let num = (UInt64(u[j + n]) << 32) | UInt64(u[j + n - 1])
            var qhat = num / vTop
            var rhat = num % vTop
            while qhat > 0xFFFF_FFFF || qhat * vNext > ((rhat << 32) | UInt64(u[j + n - 2])) {
                qhat -= 1
                rhat += vTop
                if rhat > 0xFFFF_FFFF { break }
            }
            var borrow: Int64 = 0
            var carry: UInt64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(v[i]) + carry
                carry = p >> 32
                let t = Int64(u[i + j]) - borrow - Int64(p & 0xFFFF_FFFF)
                u[i + j] = UInt32(truncatingIfNeeded: t)
                borrow = t < 0 ? 1 : 0
            }
            let t = Int64(u[j + n]) - borrow - Int64(carry)
            u[j + n] = UInt32(truncatingIfNeeded: t)
            if t < 0 {
                var c: UInt64 = 0
                for i in 0..<n {
                    let s = UInt64(u[i + j]) + UInt64(v[i]) + c
                    u[i + j] = UInt32(truncatingIfNeeded: s)
                    c = s >> 32
                }
                u[j + n] = UInt32(truncatingIfNeeded: UInt64(u[j + n]) + c)
            }
        }
        var rem = [UInt32](repeating: 0, count: n)
        for i in 0..<n {
            rem[i] = shift == 0 ? u[i] : (u[i] >> shift) | (u[i + 1] << (32 - shift))
        }
        var r = BigUInt(0)
        r.limbs = rem
        r.normalize()
        return r
    }

    func shiftedLeftOne(adding bit: Bool) -> BigUInt {
        var out = [UInt32](repeating: 0, count: limbs.count + 1)
        var carry: UInt32 = bit ? 1 : 0
        for (i, w) in limbs.enumerated() {
            out[i] = w << 1 | carry
            carry = w >> 31
        }
        out[limbs.count] = carry
        var r = BigUInt(0)
        r.limbs = out
        r.normalize()
        return r
    }

    func power(_ e: BigUInt, modulus m: BigUInt) -> BigUInt {
        var result = BigUInt(1) % m
        let base = self % m
        for i in stride(from: e.bitWidth - 1, through: 0, by: -1) {
            result = (result * result) % m
            if e.bit(i) { result = (result * base) % m }
        }
        return result
    }
}
