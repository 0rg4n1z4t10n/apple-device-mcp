import CoreGraphics
import Foundation
import MCPKit

/// Controls the phone the way Xcode 27's Device Hub does: touch, button and keyboard events go
/// to the phone's own HID daemon over CoreDevice's developer connection, screenshots come from
/// `devicectl device capture screenshot`, and apps launch through `devicectl`. Nothing is
/// installed on the phone. Needs Xcode 27 on the Mac and, on the phone, iOS 27 with Developer
/// Mode and the Xcode 27 Developer Disk Image (iOS 26 refuses remote control with error 9021).
/// Touches and typing only register while a Device Hub picture stream is held open, so the driver
/// opens one before the first touch and closes it after `streamIdleSeconds` without input.
public final class CoreDeviceDriver: PhoneDriver, ButtonControl, AppControl {
    public let name = "coredevice"
    let devicectl: Devicectl
    let deviceQuery: String?
    private var device: DeviceInfo?
    private var sockets: [String: CoreDeviceHIDSocket] = [:]
    private var gate: MediaStreamGate?
    private let gateLock = NSLock()
    private var lastInput = Date()
    private var idleTimer: DispatchSourceTimer?
    private let keepAlive: TunnelKeepAlive
    public var streamIdleSeconds: TimeInterval = 120
    /// Pause after the stream starts, before the phone accepts touches (backboardd re-matches the
    /// input surfaces asynchronously; pymobiledevice3 measured up to 0.4 s on an iPhone 11).
    public var streamSettleSeconds: Double = 0.6

    public init(devicectl: Devicectl, device: String?) {
        self.devicectl = devicectl
        self.deviceQuery = device
        self.keepAlive = TunnelKeepAlive(xcrun: devicectl.xcrun)
    }

    /// Major iOS version, if devicectl reported one.
    static func majorVersion(_ v: String?) -> Int? {
        guard let v, let first = v.split(separator: ".").first else { return nil }
        return Int(first)
    }

    /// Throws `RemoteControlUnavailable` for phones that can't take remote input this way.
    public func checkSupported() throws {
        let d = try resolveDevice()
        // iOS 27 supports it; some iOS 26 phones accept it with Xcode 27's disk image (others
        // answer error 9021 and the driver moves on). Older versions don't have the service.
        if let major = Self.majorVersion(d.osVersion), major < 26 {
            throw RemoteControlUnavailable("\(d.name) runs iOS \(d.osVersion ?? "?"); Device Hub's remote control needs iOS 27 (some iOS 26 phones work too).")
        }
    }

    /// The picture stream that unlocks touch and keyboard input, started if needed.
    func ensureStream() throws {
        gateLock.lock(); defer { gateLock.unlock() }
        lastInput = Date()
        if let gate, gate.isRunning { return }
        try checkSupported()
        gate?.stop()
        gate = nil
        // Fresh device info: the tunnel address changes whenever the tunnel is rebuilt.
        var d = try devicectl.resolve(deviceQuery ?? device?.identifier)
        keepAlive.ensure(device: d.identifier)
        if d.tunnelIPAddress == nil {
            devicectl.warmUp(device: d)
            d = try devicectl.resolve(deviceQuery ?? d.identifier)
        }
        device = d
        guard let address = d.tunnelIPAddress else {
            throw ToolError("\(d.name) has no developer tunnel to this Mac right now. Unlock it and keep it on USB or the same Wi-Fi.")
        }
        let g = MediaStreamGate(deviceIdentifier: d.identifier, deviceAddress: address)
        do {
            try g.start()
        } catch let e as CoreDeviceServiceError where e.tunnelNotConnected {
            devicectl.warmUp(device: d)
            try g.start()
        }
        gate = g
        Thread.sleep(forTimeInterval: streamSettleSeconds)
        startIdleTimer()
    }

    func startIdleTimer() {
        guard idleTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        t.schedule(deadline: .now() + 15, repeating: 15)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastInput) > self.streamIdleSeconds {
                self.releaseStream()
            }
        }
        t.resume()
        idleTimer = t
    }

    /// Ends the picture stream so the phone stops showing remote control.
    public func releaseStream() {
        gateLock.lock(); defer { gateLock.unlock() }
        gate?.stop()
        gate = nil
        keepAlive.stop()
        idleTimer?.cancel()
        idleTimer = nil
    }

    /// For the self-check: the current stream, if any.
    public var streamGate: MediaStreamGate? { gate }

    public static var frameworkAvailable: Bool { CoreDevicePrivateAPI.shared != nil }

    func resolveDevice() throws -> DeviceInfo {
        if let device { return device }
        let d = try devicectl.resolve(deviceQuery)
        device = d
        return d
    }

    /// Opens (or reuses) the socket for one HID feature, waking the tunnel once if it's idle.
    func socket(_ feature: String) throws -> CoreDeviceHIDSocket {
        if let s = sockets[feature], !s.isBroken { return s }
        sockets[feature] = nil
        let d = try resolveDevice()
        let s: CoreDeviceHIDSocket
        do {
            s = try CoreDeviceHIDSocket(deviceIdentifier: d.identifier, feature: feature)
        } catch let e as CoreDeviceServiceError where e.tunnelNotConnected {
            devicectl.warmUp(device: d)
            do {
                s = try CoreDeviceHIDSocket(deviceIdentifier: d.identifier, feature: feature)
            } catch let e as CoreDeviceServiceError {
                throw Self.explain(e, device: d)
            }
        } catch let e as CoreDeviceServiceError {
            throw Self.explain(e, device: d)
        }
        sockets[feature] = s
        return s
    }

    static func explain(_ e: CoreDeviceServiceError, device: DeviceInfo) -> ToolError {
        if e.tunnelNotConnected {
            return ToolError("\(device.name) isn't connected to this Mac right now. Unlock it and keep it on USB or the same Wi-Fi. (\(e))")
        }
        if e.unsupported {
            return ToolError("\(device.name) doesn't offer Device Hub's input service. It needs Developer Mode on and the Xcode 27 Developer Disk Image (iOS 27; Xcode mounts it the first time it connects). (\(e))")
        }
        return ToolError("CoreDevice refused the input connection to \(device.name): \(e)")
    }

    func send(_ feature: String, _ message: [String: Any]) throws {
        do {
            try socket(feature).send(message)
        } catch {
            // One reconnect: the socket drops when the phone locks or the tunnel idles out.
            sockets[feature]?.close()
            sockets[feature] = nil
            try socket(feature).send(message)
        }
    }

    func pause(_ s: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, s) * 1_000_000_000))
    }

    func digitizer(_ p: Point, _ e: CoreDeviceHIDWire.DigitizerEvent, edge: UInt64 = 0) throws {
        try ensureStream()
        var m = CoreDeviceHIDWire.digitizer(x: p.x, y: p.y, event: e)
        if edge != 0, var payload = m["payload"] as? [String: Any] {
            payload["edge"] = edge
            m["payload"] = payload
        }
        try send(CoreDeviceHIDWire.digitizerFeature, m)
    }

    func click(_ b: CoreDeviceHIDWire.Button) async throws {
        try send(CoreDeviceHIDWire.buttonFeature, CoreDeviceHIDWire.button(b, state: .down))
        try await pause(b.hold)
        try send(CoreDeviceHIDWire.buttonFeature, CoreDeviceHIDWire.button(b, state: .up))
        try await pause(0.15)
    }

    func keyboard(_ pressed: [UInt8]) throws {
        try ensureStream()
        try send(CoreDeviceHIDWire.universalFeature,
                 CoreDeviceHIDWire.uhidSend(report: CoreDeviceHIDWire.keyboardReport(pressed: pressed),
                                            serviceID: CoreDeviceHIDWire.keyboardServiceID))
    }

    func keyPress(_ usage: UInt8, modifiers: [UInt8]) async throws {
        for state in HIDKeyboard.pressSequence(usage, modifiers: modifiers) {
            try keyboard(state)
            try await pause(0.03)
        }
    }

    // MARK: PhoneDriver

    public func status() async -> [String: JSONValue] {
        var s: [String: JSONValue] = ["backend": .string(name), "coreDeviceFramework": .bool(Self.frameworkAvailable)]
        do {
            let d = try resolveDevice()
            s["device"] = d.json
            _ = try socket(CoreDeviceHIDWire.digitizerFeature)
            s["inputService"] = "connected"
            if let gate, gate.isRunning {
                s["pictureStream"] = .string("open (\(gate.packets) packets received)")
            } else {
                s["pictureStream"] = "closed (opens with the next touch)"
            }
        } catch {
            s["inputService"] = .string(String(describing: error))
        }
        return s
    }

    public func capture() async throws -> Capture {
        let d = try resolveDevice()
        let data: Data
        do {
            data = try devicectl.screenshot(device: d)
        } catch {
            devicectl.warmUp(device: d)
            data = try devicectl.screenshot(device: d)
        }
        let image = try ImageCodec.decode(data)
        // devicectl returns device pixels; iPhones are 3x (2x for older and smaller models).
        let scale: Double = image.width >= 1000 || image.height >= 2000 ? 3 : 2
        return Capture(image: image, size: Size(width: Double(image.width) / scale, height: Double(image.height) / scale))
    }

    public func tap(at p: Point, count: Int) async throws {
        for i in 0..<max(1, count) {
            if i > 0 { try await pause(0.06) }
            try digitizer(p, .start)
            try await pause(0.06)
            try digitizer(p, .end)
        }
        try await pause(0.2)
    }

    public func longPress(at p: Point, duration: Double) async throws {
        try digitizer(p, .start)
        // A held finger keeps reporting where it is; without these the phone can treat the
        // touch as stale and miss its release.
        let start = Date()
        while Date().timeIntervalSince(start) < duration {
            try await pause(min(0.1, max(0, duration - Date().timeIntervalSince(start))))
            try digitizer(p, .move)
        }
        try release(p, again: true)
        try await pause(0.2)
    }

    /// Lifts the finger. After a long hold the lift is sent once more a moment later: a dropped
    /// lift leaves the touch held, and every later tap is then ignored. A repeated lift after a
    /// moving gesture can land as a second tap on whatever slid under the finger, so those send one.
    func release(_ p: Point, edge: UInt64 = 0, again: Bool = false) throws {
        try digitizer(p, .end, edge: edge)
        guard again else { return }
        Thread.sleep(forTimeInterval: 0.05)
        try? digitizer(p, .end, edge: edge)
    }

    public func drag(from a: Point, to b: Point, duration: Double, hold: Double) async throws {
        try await gesture(from: a, to: b, duration: duration, hold: hold, edge: 0)
    }

    /// Slows to a stop and holds still before lifting, so the list doesn't keep gliding.
    public func scrollDrag(from a: Point, to b: Point) async throws {
        let steps = 40
        try digitizer(a, .start)
        try await pause(0.05)
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let e = 1 - (1 - t) * (1 - t)
            try digitizer(Point(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e), .move)
            try await pause(0.7 / Double(steps))
        }
        for _ in 0..<6 {
            try await pause(0.05)
            try digitizer(b, .move)
        }
        try release(b)
        try await pause(0.3)
    }

    func gesture(from a: Point, to b: Point, duration: Double, hold: Double, edge: UInt64, endHold: Double = 0) async throws {
        let steps = max(8, Int(duration * 60))
        try digitizer(a, .start, edge: edge)
        try await pause(max(0.01, hold))
        for p in CoordinateMapper.path(from: a, to: b, steps: steps).dropFirst() {
            try digitizer(p, .move, edge: edge)
            try await pause(duration / Double(steps))
        }
        var held = 0.0
        while held < endHold {
            try await pause(0.05)
            held += 0.05
            try digitizer(b, .move, edge: edge)
        }
        try release(b, edge: edge)
        try await pause(0.25)
    }

    public func typeText(_ text: String) async throws {
        let strokes = text.map { HIDKeyboard.usage(for: $0) }
        if strokes.allSatisfy({ $0 != nil }) {
            for case let (usage, shift)? in strokes {
                try await keyPress(usage, modifiers: shift ? [HIDKeyboard.leftShift] : [])
            }
            return
        }
        // Characters a US keyboard can't type go through the phone's clipboard and Command-V.
        let d = try resolveDevice()
        try devicectl.copyToPasteboard(text, device: d)
        try await pause(0.2)
        try await keyPress(0x19, modifiers: [HIDKeyboard.leftCommand])
    }

    public func pressCharacter(_ c: Character, modifiers: Modifiers) async throws {
        let lower = Character(c.lowercased())
        guard let (usage, shift) = HIDKeyboard.usage(for: c) ?? HIDKeyboard.usage(for: lower) else {
            throw ToolError("\(c) isn't a key on a US keyboard.")
        }
        var mods = HIDKeyboard.modifierUsages(modifiers)
        if shift, !mods.contains(HIDKeyboard.leftShift) { mods.append(HIDKeyboard.leftShift) }
        try await keyPress(usage, modifiers: mods)
    }

    public func press(_ key: NamedKey, modifiers: Modifiers) async throws {
        try await keyPress(HIDKeyboard.usage(for: key), modifiers: HIDKeyboard.modifierUsages(modifiers))
    }

    public func goHome() async throws { try await click(.home) }

    public func appSwitcher() async throws {
        try await click(.appSwitcher)
        try await pause(0.4)
    }

    public func spotlight() async throws {
        try await goHome()
        try await pause(0.5)
        try await drag(from: Point(x: 0.5, y: 0.35), to: Point(x: 0.5, y: 0.6), duration: 0.3, hold: 0.02)
        try await pause(0.4)
    }

    public func controlCenter() async throws {
        // A swipe down from the top-right edge (edge 1 = top).
        try await gesture(from: Point(x: 0.9, y: 0.0), to: Point(x: 0.9, y: 0.5), duration: 0.35, hold: 0.02, edge: 1)
        try await pause(0.4)
    }

    public func launch(bundleId: String) async throws -> Bool {
        let d = try resolveDevice()
        try devicectl.launch(bundleId: bundleId, device: d, terminateExisting: false)
        return true
    }

    // MARK: ButtonControl, AppControl

    public func pressButton(_ button: HardwareButton) async throws {
        switch button {
        case .home: try await click(.home)
        case .volumeUp: try await click(.volumeUp)
        case .volumeDown: try await click(.volumeDown)
        }
    }

    /// The side button toggles; there is no separate lock and wake.
    public func setLocked(_ locked: Bool) async throws {
        _ = try await lock(locked)
    }

    public enum LockCheck: Equatable {
        case locked(String)
        case unchanged
        case unsure(String)
    }

    /// Judges a lock press from devicectl's lock state and a screenshot after it, compared with
    /// one from before: a dark or changed screen with no unlocked report means it locked; the
    /// same picture means the press did nothing.
    static func judgeLock(reported: Bool?, before: Thumbnail?, after: Thumbnail?) -> LockCheck {
        let dark = after?.isMostlyBlack == true
        let unchanged: Bool = {
            guard let before, let after, !dark else { return false }
            return after.difference(to: before) < 0.02
        }()
        if dark { return .locked(reported == true ? "its screen went dark and it reports locked" : "its screen went dark") }
        if unchanged { return reported == true ? .unsure("devicectl reports it locked, but its screen still shows the same picture") : .unchanged }
        if reported == true { return .locked(after == nil ? "it reports locked (no screenshot to check)" : "it reports locked and its screen changed") }
        if reported == false { return .unsure("its screen changed but it still reports unlocked") }
        return after == nil ? .unsure("it reported no lock state and no screenshot came back") : .unsure("its screen changed, but it reported no lock state")
    }

    func lockCheck(_ d: DeviceInfo, before: Thumbnail?) async -> LockCheck {
        var reported = devicectl.isLocked(device: d)
        for _ in 0..<4 where reported != true {
            try? await pause(0.75)
            reported = devicectl.isLocked(device: d)
        }
        let after = (try? await capture()).flatMap { Thumbnail($0.image) }
        return Self.judgeLock(reported: reported, before: before, after: after)
    }

    public func lock(_ locked: Bool) async throws -> String {
        let d = try resolveDevice()
        let state = devicectl.isLocked(device: d)
        if !locked {
            if state == false { return "\(d.name) is already awake and unlocked; I didn't press the side button (that would lock it)." }
            try await click(.side)
            return "Pressed the side button once to wake \(d.name) to the Lock Screen (a passcode still has to be entered on the phone)."
        }
        let before = (try? await capture()).flatMap { Thumbnail($0.image) }
        if state == true, before?.isMostlyBlack != false { return "\(d.name) is already locked." }
        // A press can be dropped or held back while Device Hub's picture stream is open, so the
        // press is tried with the stream as it is, then closed, then open and closed after.
        let attempts: [(String, () async throws -> Void)] = [
            ("a side-button press", { try await self.click(.side) }),
            ("a side-button press with Device Hub's picture stream closed", { self.releaseStream(); try await self.pause(0.5); try await self.click(.side) }),
            ("a side-button press with the stream open, then closed", { try self.ensureStream(); try await self.click(.side); self.releaseStream() }),
        ]
        var tried: [String] = []
        for (what, press) in attempts {
            try await press()
            tried.append(what)
            switch await lockCheck(d, before: before) {
            case .locked(let why):
                return "Locked \(d.name) with \(what): \(why)."
            case .unsure(let why):
                return "Pressed the side button (\(tried.joined(separator: "; then "))), but I can't confirm \(d.name) locked: \(why). I stopped pressing, since another press could wake it. Check a screenshot, or lock it on the phone."
            case .unchanged:
                continue
            }
        }
        return "\(d.name) didn't lock: its screen stayed the same after \(tried.joined(separator: ", ")). Lock it on the phone."
    }

    public func terminate(bundleId: String) async throws -> Bool {
        try devicectl.terminate(bundleId: bundleId, device: try resolveDevice())
    }

    public func activeApp() async throws -> [String: JSONValue] {
        throw ToolError("The frontmost app isn't available through CoreDevice; take a screenshot instead.")
    }
}
