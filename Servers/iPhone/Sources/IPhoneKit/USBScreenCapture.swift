import AVFoundation
import CoreImage
import CoreMediaIO
import Foundation

/// Live picture of a USB-connected iPhone, the way QuickTime's "New Movie Recording" gets it:
/// CoreMediaIO exposes trusted iOS devices as capture devices once a process opts in. Works on
/// any iOS version without Developer Mode; macOS asks for Camera permission for the app that
/// runs the server. The session stays running, so later frames are immediate.
public final class USBScreenCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    public static let shared = USBScreenCapture()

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
    }

    static func screenDevices() -> [AVCaptureDevice] {
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified)
        return s.devices.filter { d in
            let m = (d.modelID + " " + d.localizedName).lowercased()
            return !m.contains("appletv") && !m.contains("apple tv")
        }
    }

    /// Picks the capture device for the phone: by UDID (the capture device's unique id), then by
    /// name, then the only iOS screen if there is just one.
    static func pick(_ devices: [AVCaptureDevice], udid: String?, name: String?) -> AVCaptureDevice? {
        func clean(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "-", with: "") }
        if let udid, !udid.isEmpty, let d = devices.first(where: { clean($0.uniqueID).contains(clean(udid)) }) { return d }
        if let name, !name.isEmpty, let d = devices.first(where: { $0.localizedName.caseInsensitiveCompare(name) == .orderedSame }) { return d }
        return devices.count == 1 ? devices[0] : nil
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
        Camera permission is needed to see the iPhone over USB (the same way QuickTime does). Turn on \
        the app that runs this server in System Settings > Privacy & Security > Camera, then restart it.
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
        throw ToolError("The iPhone's USB screen stream sent no picture. Unlock the phone and keep it on the cable.")
    }

    func start(udid: String?, name: String?, timeout: TimeInterval) async throws {
        // Devices appear a few seconds after the opt-in.
        var device: AVCaptureDevice?
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            device = Self.pick(Self.screenDevices(), udid: udid, name: name)
            if device != nil { break }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard let device else {
            let seen = Self.screenDevices().map(\.localizedName)
            throw ToolError("No iPhone screen is available over USB\(seen.isEmpty ? "" : " (seen: \(seen.joined(separator: ", ")))"). Connect it with a cable, unlock it and tap Trust.")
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
