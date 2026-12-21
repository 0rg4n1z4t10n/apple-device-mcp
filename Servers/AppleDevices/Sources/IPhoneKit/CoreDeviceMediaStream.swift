import Darwin
import Foundation
import ObjectiveC
import XPC

/// The Mac's end of the CoreDevice developer tunnel. devicectl reports the phone's tunnel address
/// (`<prefix>::1`); the Mac holds an address in the same prefix on a `utun` interface.
public enum TunnelAddress {
    public struct Interface: Equatable {
        public var name: String
        public var address: String
        public init(name: String, address: String) {
            self.name = name
            self.address = address
        }
    }

    static func bare(_ a: String) -> String {
        String(a.split(separator: "%").first ?? Substring(a)).lowercased()
    }

    /// `fdd2:1234::1` -> `fdd2:1234`.
    public static func prefix(ofDeviceAddress a: String) -> String? {
        let s = bare(a)
        guard s.contains(":"), let r = s.range(of: "::", options: .backwards), r.lowerBound > s.startIndex else { return nil }
        return String(s[..<r.lowerBound])
    }

    public static func pick(deviceAddress: String, from interfaces: [Interface]) -> Interface? {
        guard let p = prefix(ofDeviceAddress: deviceAddress) else { return nil }
        let device = bare(deviceAddress)
        return interfaces.first { i in
            let a = bare(i.address)
            return i.name.hasPrefix("utun") && a.hasPrefix(p + "::") && a != device
        }.map { Interface(name: $0.name, address: bare($0.address)) }
    }

    /// The IPv6 addresses of this Mac's interfaces.
    public static func localIPv6() -> [Interface] {
        var result: [Interface] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(Interface(name: String(cString: ifa.pointee.ifa_name), address: String(cString: host)))
            }
        }
        return result
    }
}

/// The negotiation offer for a screen stream, made by Apple's own AVConference framework (the
/// FaceTime media stack), mode 5 = CoreDeviceScreenSharing, as ipb (MIT) found.
public enum AVCOffer {
    static let framework = "/System/Library/PrivateFrameworks/AVConference.framework/AVConference"

    /// Makes the offer in a child `iphone-mcp avc-offer` process when running as the server, so a
    /// crash inside the private framework can't take the server down.
    public static func makeIsolated(executable: String? = Bundle.main.executablePath) throws -> Data {
        guard let executable, ["iphone-mcp", "apple-device-mcp"].contains(URL(fileURLWithPath: executable).lastPathComponent) else {
            return try make()
        }
        let r = try ProcessRunner().run(executable, ["avc-offer"], timeout: 20)
        let text = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.status == 0, let data = Data(base64Encoded: text), !data.isEmpty else {
            let why = r.stderr.isEmpty ? "the helper ended with status \(r.status)" : r.stderr
            throw ToolError("Couldn't create the screen-sharing offer with macOS's AVConference framework: \(why.prefix(300))")
        }
        return data
    }

    public static func make() throws -> Data {
        guard dlopen(framework, RTLD_NOW | RTLD_GLOBAL) != nil else {
            throw ToolError("macOS's AVConference framework couldn't be loaded, so the iPhone's picture stream can't be started.")
        }
        guard let cls = NSClassFromString("AVCMediaStreamNegotiator"),
              let msgSend = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend") else {
            throw ToolError("This macOS has no AVCMediaStreamNegotiator, so the iPhone's picture stream can't be started.")
        }
        typealias ObjMsg = @convention(c) (UnsafeMutableRawPointer, Selector) -> UnsafeMutableRawPointer?
        typealias InitMsg = @convention(c) (UnsafeMutableRawPointer, Selector, Int, UnsafeMutableRawPointer, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
        typealias BoolMsg = @convention(c) (UnsafeMutableRawPointer, Selector) -> Int8
        let objMsg = unsafeBitCast(msgSend, to: ObjMsg.self)
        let initMsg = unsafeBitCast(msgSend, to: InitMsg.self)
        let boolMsg = unsafeBitCast(msgSend, to: BoolMsg.self)

        let options = NSDictionary()
        // `cls as AnyObject` is the class object itself; a bit cast of the metatype would give
        // Swift's wrapper metadata for an Objective-C class, which isn't a valid receiver.
        let classObject: AnyObject = cls as AnyObject
        return try withExtendedLifetime((options, classObject)) { () throws -> Data in
            let classPtr = Unmanaged.passUnretained(classObject).toOpaque()
            guard let allocated = objMsg(classPtr, NSSelectorFromString("alloc")),
                  let negotiator = initMsg(allocated, NSSelectorFromString("initWithMode:options:error:"), 5,
                                           Unmanaged.passUnretained(options).toOpaque(), nil) else {
                throw ToolError("AVConference refused to set up a screen-sharing negotiation.")
            }
            // The negotiator is kept (never released): it's tiny and made once per stream.
            guard boolMsg(negotiator, NSSelectorFromString("createOffer")) != 0,
                  let offerPtr = objMsg(negotiator, NSSelectorFromString("offer")) else {
                throw ToolError("AVConference couldn't create a screen-sharing offer.")
            }
            let offer = Unmanaged<NSData>.fromOpaque(offerPtr).takeUnretainedValue() as Data
            guard !offer.isEmpty else { throw ToolError("AVConference made an empty screen-sharing offer.") }
            return offer
        }
    }
}

/// Why CoreDevice remote control can't be used on this phone, so another route should be tried.
public struct RemoteControlUnavailable: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Keeps a Device Hub picture stream open while touches and typing are sent. On iOS 27 the phone
/// only accepts touch and keyboard reports while the same Mac holds a screen stream started with
/// `mediastreamstart` (otherwise backboardd drops them as coming from an "unsupported service");
/// buttons work without it. The RTP payload itself is read and thrown away. The phone shows that
/// the Mac is controlling it, and its camera and microphone apps are blocked, while this is open,
/// so the driver closes it after a quiet spell.
public final class MediaStreamGate {
    public static let feature = "com.apple.coredevice.feature.startmediastream"
    public static let startAction = "com.apple.coredevice.action.mediastreamstart"
    public static let stopAction = "com.apple.coredevice.action.mediastreamstop"

    /// CoreDevice error codes the phone returns.
    public static let needsIOS27Code: Int64 = 9021
    public static let cameraInUseCode: Int64 = 9022

    public let deviceIdentifier: String
    public let deviceAddress: String
    private var control: CoreDeviceHIDSocket?
    private var rtp: Int32 = -1
    private let lock = NSLock()
    private var running = false
    private var packetCount = 0
    private var byteCount = 0
    public private(set) var hostInterface: TunnelAddress.Interface?

    public init(deviceIdentifier: String, deviceAddress: String) {
        self.deviceIdentifier = deviceIdentifier
        self.deviceAddress = deviceAddress
    }

    deinit { stop() }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running && !(control?.isBroken ?? true)
    }

    /// RTP packets received so far (proof the stream is flowing).
    public var packets: Int {
        lock.lock(); defer { lock.unlock() }
        return packetCount
    }

    public static func startInput(receiverIP: String, receiverPort: UInt16, senderIP: String, offer: Data, sessionID: UUID) -> [String: Any] {
        [
            "receiverIP": receiverIP,
            "receiverPort": UInt64(receiverPort),
            "senderIP": senderIP,
            "senderPort": UInt64(51000),
            "timeout": UInt64(30),
            "type": "video",
            "direction": "output",
            "negotiatorOffer": offer,
            "clientSupportedFeatures": UInt64(972),
            "options": ["avcMediaStreamOptionClientSessionID": ["uuid": sessionID] as [String: Any]] as [String: Any],
        ]
    }

    /// Turns a refusal into the error a caller can act on.
    public static func classify(_ e: CoreDeviceServiceError) -> Error {
        if e.code == needsIOS27Code {
            return RemoteControlUnavailable("The phone refused remote control: Device Hub's touch input needs iOS 27. (\(e))")
        }
        if e.unsupported {
            return RemoteControlUnavailable("The phone doesn't offer Device Hub's screen stream, which touch input needs. It needs iOS 27, Developer Mode and the Xcode 27 Developer Disk Image. (\(e))")
        }
        if e.code == cameraInUseCode {
            return ToolError("The phone's camera or microphone is in use by an app (for example Camera or Voice Memos). iOS won't accept remote touches while it is; close that app on the phone and try again. (\(e))")
        }
        if e.tunnelNotConnected { return e }
        return ToolError("The phone refused the screen stream that touch input needs: \(e)")
    }

    public func start() throws {
        if isRunning { return }
        stop()
        let interfaces = TunnelAddress.localIPv6()
        guard let host = TunnelAddress.pick(deviceAddress: deviceAddress, from: interfaces) else {
            throw RemoteControlUnavailable("Couldn't find this Mac's end of the developer tunnel to the phone (phone address \(deviceAddress)).")
        }
        hostInterface = host
        let offer: Data
        do {
            offer = try AVCOffer.makeIsolated()
        } catch {
            throw RemoteControlUnavailable(String(describing: error))
        }

        let fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw ToolError("Couldn't open a UDP socket: \(String(cString: strerror(errno)))") }
        var ok = false
        defer { if !ok { Darwin.close(fd) } }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        var big: Int32 = 4 * 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var sa = sockaddr_in6()
        sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sa.sin6_family = sa_family_t(AF_INET6)
        guard inet_pton(AF_INET6, host.address, &sa.sin6_addr) == 1 else {
            throw ToolError("Bad tunnel address \(host.address).")
        }
        sa.sin6_scope_id = if_nametoindex(host.name)
        let bound = withUnsafePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard bound == 0 else {
            throw ToolError("Couldn't listen on the developer tunnel [\(host.address)%\(host.name)]: \(String(cString: strerror(errno)))")
        }
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &sa) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        let port = UInt16(bigEndian: sa.sin6_port)
        guard port != 0 else { throw ToolError("The picture-stream socket got no port.") }

        let control = try CoreDeviceHIDSocket(deviceIdentifier: deviceIdentifier, feature: Self.feature)
        let input = Self.startInput(receiverIP: host.address, receiverPort: port,
                                    senderIP: TunnelAddress.bare(deviceAddress), offer: offer, sessionID: UUID())
        let reply = try control.request(CoreDeviceAction.message(action: Self.startAction, deviceIdentifier: deviceIdentifier, input: input))
        if let e = CoreDeviceServiceError.from(reply: reply) {
            control.close()
            throw Self.classify(e)
        }
        ok = true
        lock.lock()
        self.control = control
        self.rtp = fd
        self.running = true
        lock.unlock()

        let thread = Thread { [weak self] in self?.drain(fd) }
        thread.name = "iphone-mcp.media-drain"
        thread.start()
    }

    private func drain(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            lock.lock()
            let keepGoing = running && rtp == fd
            lock.unlock()
            if !keepGoing { return }
            let n = recv(fd, &buffer, buffer.count, 0)
            if n > 0 {
                lock.lock()
                packetCount += 1
                byteCount += n
                lock.unlock()
            } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                return
            }
        }
    }

    /// Ends the stream on the phone (so it stops showing remote control) and closes the socket.
    public func stop() {
        lock.lock()
        let control = self.control
        let fd = rtp
        self.control = nil
        rtp = -1
        running = false
        lock.unlock()
        if let control {
            _ = try? control.request(CoreDeviceAction.message(action: Self.stopAction, deviceIdentifier: deviceIdentifier,
                                                              input: ["stopAll": true]), timeout: 3)
            control.close()
        }
        if fd >= 0 { Darwin.close(fd) }
    }
}

/// Holds the CoreDevice tunnel open. The tunnel is a lease that drops about 10 s after the last
/// devicectl client leaves, and service sockets don't renew it, so (as ipb found) one resident
/// `devicectl device notification observe` keeps it up. It ends itself after `budget` seconds,
/// so a crash of this server can't hold the phone forever.
public final class TunnelKeepAlive {
    private let xcrun: String
    private var process: Process?
    private var deviceIdentifier: String?
    private let lock = NSLock()
    private static var all: [TunnelKeepAlive] = []
    private static var installedExitHook = false

    public init(xcrun: String = "/usr/bin/xcrun") {
        self.xcrun = xcrun
    }

    public static func arguments(device: String, budget: Int) -> [String] {
        ["devicectl", "device", "notification", "observe", "--device", device,
         "--name", "io.github.0rg4n1z4t10n.iphone-mcp.keepalive",
         "--session-timeout", String(budget), "--timeout", String(budget)]
    }

    public func ensure(device: String, budget: Int = 600) {
        lock.lock(); defer { lock.unlock() }
        if let p = process, p.isRunning, deviceIdentifier == device { return }
        process?.terminate()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: xcrun)
        p.arguments = Self.arguments(device: device, budget: budget)
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do {
            try p.run()
            process = p
            deviceIdentifier = device
            Self.register(self)
        } catch {
            process = nil
        }
    }

    public func stop() {
        lock.lock()
        let p = process
        process = nil
        lock.unlock()
        if let p, p.isRunning { p.terminate() }
    }

    private static func register(_ k: TunnelKeepAlive) {
        if !all.contains(where: { $0 === k }) { all.append(k) }
        guard !installedExitHook else { return }
        installedExitHook = true
        atexit { TunnelKeepAlive.all.forEach { $0.stop() } }
    }
}
