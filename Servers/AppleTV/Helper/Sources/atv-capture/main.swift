// atv-capture: grab a frame from an Apple TV (or iPhone/iPad) the way QuickTime does.
//
// QuickTime's "New Movie Recording" lists Apple TVs and USB iOS devices as cameras.
// They come from CoreMediaIO "screen capture devices", which AVFoundation hides
// until a process opts in with kCMIOHardwarePropertyAllowScreenCaptureDevices.
//
// Usage:
//   atv-capture list [--wait SECONDS]
//   atv-capture snapshot [--name SUBSTRING] [--out FILE.png] [--wait SECONDS] [--skip FRAMES]
//   atv-capture serve [--name SUBSTRING] [--wait SECONDS]
//       Keeps the capture running. Prints {"ready":...} once the first frame arrives, then answers
//       one JSON line per stdin command: "frame /path/out.png" writes the newest frame; "quit" exits.
//
// Prints JSON on stdout. Exit code 0 on success, 1 on failure (JSON {"error": ...}).

import AVFoundation
import CoreImage
import CoreMediaIO
import Foundation
import ImageIO
import UniformTypeIdentifiers

func emit(_ obj: [String: Any], code: Int32 = 0) -> Never {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
    exit(code)
}

func fail(_ message: String) -> Never { emit(["error": message], code: 1) }

func allowScreenCaptureDevices() {
    var prop = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    var allow: UInt32 = 1
    let size = UInt32(MemoryLayout<UInt32>.size)
    CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, size, &allow)
}

func captureDevices() -> [AVCaptureDevice] {
    var types: [AVCaptureDevice.DeviceType] = []
    if #available(macOS 14.0, *) {
        types.append(.external)
    } else {
        types.append(.externalUnknown)
    }
    var seen = Set<String>()
    var out: [AVCaptureDevice] = []
    for media in [AVMediaType.muxed, AVMediaType.video] {
        let s = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: media, position: .unspecified)
        for d in s.devices where !seen.contains(d.uniqueID) {
            seen.insert(d.uniqueID)
            out.append(d)
        }
    }
    return out
}

func describe(_ d: AVCaptureDevice) -> [String: Any] {
    [
        "name": d.localizedName,
        "uniqueID": d.uniqueID,
        "model": d.modelID,
        "manufacturer": d.manufacturer,
        "muxed": d.hasMediaType(.muxed),
        "video": d.hasMediaType(.video),
    ]
}

// Screen-capture devices show up a moment after the opt-in, so poll for them.
func waitForDevices(seconds: Double, matching: ((AVCaptureDevice) -> Bool)? = nil) -> [AVCaptureDevice] {
    let deadline = Date().addingTimeInterval(seconds)
    var found = captureDevices()
    while Date() < deadline {
        if let m = matching, found.contains(where: m) { break }
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        found = captureDevices()
    }
    return found
}

func looksLikeAppleTV(_ d: AVCaptureDevice) -> Bool {
    let s = (d.modelID + " " + d.localizedName).lowercased()
    return s.contains("appletv") || s.contains("apple tv")
}

func isScreenSource(_ d: AVCaptureDevice) -> Bool {
    // Webcams are video-only; screen capture devices from Apple hardware are muxed.
    d.hasMediaType(.muxed) || looksLikeAppleTV(d) || d.modelID.lowercased().contains("ios")
}

// With no name given, prefer something that looks like an Apple TV, then any screen source.
func pickDevice(_ devices: [AVCaptureDevice], name: String?) -> AVCaptureDevice? {
    if let n = name { return devices.first { $0.localizedName.lowercased().contains(n) } }
    return devices.first(where: looksLikeAppleTV) ?? devices.first(where: isScreenSource)
}

final class FrameGrabber: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let skip: Int
    var count = 0
    var image: CGImage?
    let done = DispatchSemaphore(value: 0)
    let ctx = CIContext()
    // Serve mode keeps a reference to the newest pixel buffer and converts it only when asked,
    // so a 4K stream costs nothing between requests.
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var latestAt = Date.distantPast
    var keepLatest = false

    init(skip: Int) { self.skip = skip }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        count += 1
        if count <= skip { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if keepLatest {
            lock.lock(); latest = pb; latestAt = Date(); lock.unlock()
        }
        if image == nil {
            let ci = CIImage(cvPixelBuffer: pb)
            if let cg = ctx.createCGImage(ci, from: ci.extent) {
                image = cg
                done.signal()
            }
        }
    }

    func newest() -> (CGImage, Date)? {
        lock.lock()
        let pb = latest
        let at = latestAt
        lock.unlock()
        guard let buffer = pb else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return nil }
        return (cg, at)
    }
}

func writePNG(_ image: CGImage, to url: URL) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

// -- argument parsing ----------------------------------------------------------
var args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "list"
if !args.isEmpty { args.removeFirst() }
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
if command == "--version" || command == "version" { emit(["version": "1"]) }

let wait = Double(option("--wait") ?? "") ?? 6.0
allowScreenCaptureDevices()

switch command {
case "list":
    let devices = waitForDevices(seconds: wait)
    emit(["devices": devices.map(describe), "authorization": "\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)"])

case "snapshot", "serve":
    let name = option("--name")?.lowercased()
    let skip = Int(option("--skip") ?? "") ?? 8
    let devices = waitForDevices(seconds: wait, matching: { pickDevice([$0], name: name) != nil })
    guard let device = pickDevice(devices, name: name) else {
        let seen = devices.map { "\($0.localizedName) [\($0.modelID)]" }.joined(separator: ", ")
        fail("No Apple TV capture device found" + (seen.isEmpty ? "." : ". Seen: " + seen) +
             " Check that QuickTime Player > File > New Movie Recording can show the Apple TV.")
    }

    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
        let sem = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .video) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 60)
    }
    if AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
        fail("Camera access is not allowed for this app. Allow it in System Settings > Privacy & Security > Camera for the app that runs the server (for example Terminal or Claude).")
    }

    let session = AVCaptureSession()
    guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
        fail("Could not open \(device.localizedName) for capture.")
    }
    session.addInput(input)
    let output = AVCaptureVideoDataOutput()
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    output.alwaysDiscardsLateVideoFrames = true
    let grabber = FrameGrabber(skip: skip)
    grabber.keepLatest = (command == "serve")
    let queue = DispatchQueue(label: "frames")
    output.setSampleBufferDelegate(grabber, queue: queue)
    guard session.canAddOutput(output) else { fail("Could not add a video output.") }
    session.addOutput(output)
    session.startRunning()
    // The first connection can wait on an "Allow" prompt on the TV, so give it time.
    let firstFrameWait = max(wait, Double(option("--first-frame-timeout") ?? "") ?? 45)
    let result = grabber.done.wait(timeout: .now() + firstFrameWait)
    guard result == .success, let image = grabber.image else {
        session.stopRunning()
        fail("No picture arrived from \(device.localizedName). If the TV asks to allow this Mac, choose Allow and try again.")
    }

    if command == "snapshot" {
        session.stopRunning()
        let out = URL(fileURLWithPath: option("--out") ?? NSTemporaryDirectory() + "atv-capture.png")
        guard writePNG(image, to: out) else { fail("Could not write \(out.path).") }
        emit(["path": out.path, "device": device.localizedName, "width": image.width, "height": image.height])
    }

    func say(_ obj: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data("{}".utf8)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
    say(["ready": true, "device": device.localizedName, "model": device.modelID, "width": image.width, "height": image.height])
    while let line = readLine(strippingNewline: true) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        guard let cmd = parts.first else { continue }
        if cmd == "quit" { break }
        if cmd == "frame", parts.count == 2 {
            guard let newest = grabber.newest() else { say(["error": "no frame yet"]); continue }
            let (img, at) = newest
            let url = URL(fileURLWithPath: parts[1])
            if writePNG(img, to: url) {
                say(["path": url.path, "width": img.width, "height": img.height,
                     "age_ms": Int(Date().timeIntervalSince(at) * 1000), "running": session.isRunning])
            } else {
                say(["error": "could not write \(url.path)"])
            }
            continue
        }
        say(["error": "unknown command \(cmd)"])
    }
    session.stopRunning()
    exit(0)

default:
    fail("Unknown command \(command). Use list or snapshot.")
}
