import AVFoundation
import CoreImage
import CoreMediaIO
import Foundation

/// Live picture of a device the way QuickTime's "New Movie Recording" gets it: CoreMediaIO
/// exposes trusted iPhones and iPads (USB) and Apple TVs (wireless), and any other device macOS
/// offers as a screen, as capture devices once a process opts in. Works without Developer Mode;
/// macOS asks for Camera permission for the app that runs the server. Each device gets its own
/// session (see `QuickTimeCapture`), which stays running, so later frames are immediate.
public final class USBScreenCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    /// The iPhone/iPad session the touch-screen tools use when no device key is given.
    public static let shared = USBScreenCapture(excludeTV: true)

    /// True for the iPhone default: an Apple TV is never picked as "the only device".
    let excludeTV: Bool
    public init(excludeTV: Bool = false) {
        self.excludeTV = excludeTV
        super.init()
    }

    private let queue = DispatchQueue(label: "iphone-mcp.usb-capture")
    private let lock = NSLock()
    private var session: AVCaptureSession?
    private var deviceID: String?
    private var latest: CVPixelBuffer?
    private var latestAt = Date.distantPast
    private var frameTotal = 0
    private let ciContext = CIContext()
    private static var optedIn = false

    static func optIn() {
        guard !optedIn else { return }
        optedIn = true
        var prop = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
        // Apple TVs (and other AirPlay screens) are wireless screen capture devices, a second
        // opt-in: kCMIOHardwarePropertyAllowWirelessScreenCaptureDevices ('wscd').
        var wireless = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(0x7773_6364),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &wireless, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
    }

    /// Every screen macOS offers as a capture device (muxed or video-only), any device type.
    public static func screenDevices() -> [AVCaptureDevice] {
        var seen = Set<String>()
        var out: [AVCaptureDevice] = []
        for media in [AVMediaType.muxed, AVMediaType.video] {
            let s = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: media, position: .unspecified)
            for d in s.devices where !seen.contains(d.uniqueID) {
                // Continuity Camera shows a nearby iPhone's camera ("… Camera"), not its screen.
                if isContinuityCamera(d) { continue }
                // Webcams and capture cards are video devices too; screens of Apple devices are
                // made by Apple and aren't the Mac's own camera.
                let m = (d.modelID + " " + d.localizedName + " " + d.manufacturer).lowercased()
                if media == .video && !(m.contains("apple") || m.contains("iphone") || m.contains("ipad") || m.contains("vision")) { continue }
                seen.insert(d.uniqueID)
                out.append(d)
            }
        }
        return out
    }

    static func isContinuityCamera(_ d: AVCaptureDevice) -> Bool {
        if #available(macOS 14.0, *), d.deviceType == .continuityCamera { return true }
        if #available(macOS 13.0, *), d.isContinuityCamera { return true }
        // A screen offers sound and picture together; a camera only picture. A phone camera is
        // named "<name> Camera" and modeled by its hardware id, a screen by "iOS Device".
        return !d.hasMediaType(.muxed) && d.localizedName.hasSuffix(" Camera") && !d.modelID.lowercased().contains("ios device")
    }

    static func isTV(_ d: AVCaptureDevice) -> Bool {
        let m = (d.modelID + " " + d.localizedName).lowercased()
        return m.contains("appletv") || m.contains("apple tv")
    }

    /// Picks the capture device: by UDID (the capture device's unique id), then by exact name,
    /// then by partial name, then the only screen if there is just one.
    static func pick(_ devices: [AVCaptureDevice], udid: String?, name: String?, excludeTV: Bool = false) -> AVCaptureDevice? {
        func clean(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "-", with: "") }
        if let udid, !udid.isEmpty, let d = devices.first(where: { clean($0.uniqueID).contains(clean(udid)) }) { return d }
        if let name, !name.isEmpty {
            if let d = devices.first(where: { $0.localizedName.caseInsensitiveCompare(name) == .orderedSame }) { return d }
            let partial = devices.filter { $0.localizedName.localizedCaseInsensitiveContains(name) || name.localizedCaseInsensitiveContains($0.localizedName) }
            if partial.count == 1 { return partial[0] }
        }
        let pool = excludeTV ? devices.filter { !isTV($0) } : devices
        return pool.count == 1 ? pool[0] : nil
    }

    /// Name, unique id and model of every capture screen, waiting up to `wait` seconds for them
    /// to appear after the opt-in.
    public static func list(wait: TimeInterval) async -> [[String: String]] {
        optIn()
        // Screens keep appearing for a few seconds after the opt-in (a wired phone at once, an
        // Apple TV over the network later), so wait until the list has stopped changing.
        let start = Date()
        let deadline = start.addingTimeInterval(wait)
        var devices = screenDevices()
        var changedAt = start
        while Date() < deadline {
            if !devices.isEmpty && Date().timeIntervalSince(start) > min(wait, 4) && Date().timeIntervalSince(changedAt) > 1.5 { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
            let now = screenDevices()
            if Set(now.map(\.uniqueID)) != Set(devices.map(\.uniqueID)) { changedAt = Date() }
            devices = now
        }
        return devices.map { ["name": $0.localizedName, "uniqueID": $0.uniqueID, "model": $0.modelID, "manufacturer": $0.manufacturer] }
    }

    private static var askTimedOut = false

    /// Asks for Camera permission, giving up after `timeout`: with no one at the Mac (or no
    /// window to show the prompt in) the request never returns.
    static func requestAccess(timeout: TimeInterval) async -> Bool? {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func run(_ f: () -> Void) {
                lock.lock(); defer { lock.unlock() }
                if done { return }
                done = true
                f()
            }
        }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool?, Never>) in
            let once = Once()
            AVCaptureDevice.requestAccess(for: .video) { granted in once.run { c.resume(returning: granted) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.run { c.resume(returning: nil) } }
        }
    }

    static func ensureCameraAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return
        case .notDetermined:
            if askTimedOut { break }
            switch await requestAccess(timeout: 30) {
            case .some(true): return
            case .some(false): break
            case .none: askTimedOut = true
            }
        default: break
        }
        throw ToolError("""
        Camera permission is needed to see the device the way QuickTime does. Turn on the app that \
        runs this server in System Settings > Privacy & Security > Camera, then restart it.
        """)
    }

    /// A frame from the phone, starting the capture if needed.
    public func frame(udid: String?, name: String?, timeout: TimeInterval = 10) async throws -> CGImage {
        try await Self.ensureCameraAccess()
        Self.optIn()
        if session == nil || deviceID == nil {
            try await start(udid: udid, name: name, timeout: timeout)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let img = newest() { return img }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ToolError("The device's QuickTime-style screen stream sent no picture. Unlock it (an iPhone or iPad stays on the cable; an Apple TV stays awake on the same network).")
    }

    func start(udid: String?, name: String?, timeout: TimeInterval) async throws {
        // Devices appear a few seconds after the opt-in.
        var device: AVCaptureDevice?
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            device = Self.pick(Self.screenDevices(), udid: udid, name: name, excludeTV: excludeTV)
            if device != nil { break }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard let device else {
            let seen = Self.screenDevices().map(\.localizedName)
            throw ToolError("No matching screen is available the way QuickTime sees it\(seen.isEmpty ? "" : " (seen: \(seen.joined(separator: ", ")))"). Connect an iPhone or iPad with a cable, unlock it and tap Trust; an Apple TV has to be awake on the same network and allowed in QuickTime once.")
        }
        let s = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard s.canAddInput(input) else { throw ToolError("Can't capture \(device.localizedName).") }
        s.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard s.canAddOutput(output) else { throw ToolError("Can't read frames from \(device.localizedName).") }
        s.addOutput(output)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                s.startRunning()
                c.resume()
            }
        }
        session = s
        deviceID = device.uniqueID
    }

    /// Frames received since the capture started.
    public var frameCount: Int {
        lock.lock(); defer { lock.unlock() }
        return frameTotal
    }

    public var isCapturing: Bool { session?.isRunning ?? false }

    public func stop() {
        session?.stopRunning()
        session = nil
        deviceID = nil
        lock.lock(); latest = nil; lock.unlock()
    }

    func newest() -> CGImage? {
        lock.lock()
        let pb = latest
        lock.unlock()
        guard let pb else { return nil }
        let ci = CIImage(cvPixelBuffer: pb)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        latest = pb
        latestAt = Date()
        frameTotal += 1
        lock.unlock()
    }

    /// Converts a capture frame (device pixels) into a Capture with a point size.
    public static func capture(from image: CGImage) -> Capture {
        let scale: Double = image.width >= 1000 || image.height >= 2000 ? 3 : 2
        return Capture(image: image, size: Size(width: Double(image.width) / scale, height: Double(image.height) / scale))
    }
}

/// One QuickTime-style capture session per device, so several devices can be watched at once.
public enum QuickTimeCapture {
    private static let lock = NSLock()
    private static var sessions: [String: USBScreenCapture] = [:]

    /// The session for a device key (its UDID or name). iPhones keep using `USBScreenCapture.shared`.
    public static func session(for key: String) -> USBScreenCapture {
        lock.lock(); defer { lock.unlock() }
        if let s = sessions[key] { return s }
        let s = USBScreenCapture()
        sessions[key] = s
        return s
    }

    public static func stopAll() {
        lock.lock()
        let all = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        all.forEach { $0.stop() }
        USBScreenCapture.shared.stop()
    }
}
