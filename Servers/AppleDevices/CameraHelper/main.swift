// AppleDeviceCamera: the small app apple-device-mcp starts to use an iPhone's camera and
// microphone through Continuity Camera. It is an app (not the server itself) so that macOS asks
// for and remembers the camera and microphone permission for it, and so its Info.plist can opt in
// to Continuity Camera devices (NSCameraUseContinuityCameraDeviceType), without which they send no
// frames.
//
//   AppleDeviceCamera list   --result FILE
//   AppleDeviceCamera photo  --result FILE --file OUT.jpg [--device NAME] [--desk-view]
//   AppleDeviceCamera video  --result FILE --file OUT.mov --seconds N [--device NAME] [--desk-view] [--no-audio]
//   AppleDeviceCamera audio  --result FILE --file OUT.m4a --seconds N [--device NAME]
//
// The server launches it with `open -W -g -n -a AppleDeviceCamera.app --args ...` and reads the JSON
// it writes to --result. It never opens a camera except for these commands.

import AVFoundation
import Foundation
import ImageIO

var args = Array(CommandLine.arguments.dropFirst())
let command = args.isEmpty ? "list" : args.removeFirst()
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let resultPath = opt("--result")

func finish(_ obj: [String: Any], code: Int32 = 0) -> Never {
    let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted])) ?? Data("{}".utf8)
    if let resultPath { try? data.write(to: URL(fileURLWithPath: resultPath)) } else { FileHandle.standardOutput.write(data) }
    exit(code)
}
func fail(_ message: String) -> Never { finish(["ok": false, "error": message], code: 1) }

// MARK: Devices

func videoDevices() -> [AVCaptureDevice] {
    var types: [AVCaptureDevice.DeviceType] = [.deskViewCamera]
    if #available(macOS 14.0, *) { types += [.continuityCamera, .external] } else { types += [.externalUnknown] }
    return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
        .filter { $0.isContinuityCamera || $0.deviceType == .deskViewCamera }
}

func audioDevices() -> [AVCaptureDevice] {
    var types: [AVCaptureDevice.DeviceType] = []
    if #available(macOS 14.0, *) { types = [.microphone, .external] } else { types = [.builtInMicrophone, .externalUnknown] }
    return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .audio, position: .unspecified).devices
        .filter { $0.modelID.lowercased().hasPrefix("iphone") || $0.localizedName.lowercased().contains("iphone") }
}

func describe(_ d: AVCaptureDevice, kind: String) -> [String: Any] {
    ["name": d.localizedName, "uniqueID": d.uniqueID, "model": d.modelID, "kind": kind]
}

/// Continuity Camera devices take a few seconds to show up after something looks for them.
func waitFor(_ find: () -> AVCaptureDevice?, seconds: Double) -> AVCaptureDevice? {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if let d = find() { return d }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }
    return find()
}

func pickVideo(deskView: Bool) -> AVCaptureDevice? {
    let name = opt("--device")?.lowercased()
    return waitFor({
        videoDevices().first { d in
            (deskView == (d.deviceType == .deskViewCamera)) && (name == nil || d.localizedName.lowercased().contains(name!))
        }
    }, seconds: 20)
}

func pickAudio() -> AVCaptureDevice? {
    let name = opt("--device")?.lowercased()
    return waitFor({ audioDevices().first { name == nil || $0.localizedName.lowercased().contains(name!) } }, seconds: 20)
}

func requireAccess(_ media: AVMediaType) {
    let sem = DispatchSemaphore(value: 0)
    var granted = AVCaptureDevice.authorizationStatus(for: media) == .authorized
    if !granted {
        AVCaptureDevice.requestAccess(for: media) { g in granted = g; sem.signal() }
        while sem.wait(timeout: .now() + 0.2) == .timedOut { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    }
    if !granted {
        fail("macOS hasn't allowed AppleDeviceCamera to use the \(media == .video ? "camera" : "microphone"). Allow it in System Settings > Privacy & Security > \(media == .video ? "Camera" : "Microphone"), then try again.")
    }
}

let notFound = "No iPhone camera is available through Continuity Camera. The iPhone has to be locked, near this Mac (or on its cable), signed in to the same Apple Account, with Continuity Camera on in Settings > General > AirPlay & Continuity, and nothing else using it."

// MARK: Capture

final class PhotoTaker: NSObject, AVCapturePhotoCaptureDelegate {
    let done = DispatchSemaphore(value: 0)
    var data: Data?
    var error: Error?
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        self.data = photo.fileDataRepresentation()
        self.error = error
        done.signal()
    }
}

final class Recorder: NSObject, AVCaptureFileOutputRecordingDelegate {
    let done = DispatchSemaphore(value: 0)
    var error: Error?
    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        self.error = error
        done.signal()
    }
}

func wait(_ sem: DispatchSemaphore, seconds: Double) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if sem.wait(timeout: .now() + 0.1) == .success { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return false
}

func session(with inputs: [AVCaptureDevice]) -> AVCaptureSession {
    let s = AVCaptureSession()
    s.beginConfiguration()
    for d in inputs {
        guard let input = try? AVCaptureDeviceInput(device: d), s.canAddInput(input) else { fail("Can't use \(d.localizedName) as an input.") }
        s.addInput(input)
    }
    return s
}

func settle(_ seconds: Double) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

func isMostlyDark(_ jpeg: Data) -> Bool {
    guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
          let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                  kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary) else { return false }
    let w = img.width, h = img.height
    var px = [UInt8](repeating: 0, count: w * h)
    let ok = px.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    guard ok, !px.isEmpty else { return false }
    return Double(px.filter { $0 < 16 }.count) / Double(px.count) > 0.97
}

switch command {
case "list":
    let cams = videoDevices().map { describe($0, kind: $0.deviceType == .deskViewCamera ? "desk_view" : "camera") }
    let mics = audioDevices().map { describe($0, kind: "microphone") }
    // Give devices a moment to appear when none are seen yet.
    if cams.isEmpty && mics.isEmpty {
        settle(5)
        finish(["ok": true, "devices": videoDevices().map { describe($0, kind: $0.deviceType == .deskViewCamera ? "desk_view" : "camera") } + audioDevices().map { describe($0, kind: "microphone") }])
    }
    finish(["ok": true, "devices": cams + mics])

case "photo":
    guard let file = opt("--file") else { fail("--file is required") }
    requireAccess(.video)
    guard let cam = pickVideo(deskView: args.contains("--desk-view")) else { fail(notFound) }
    let s = session(with: [cam])
    let out = AVCapturePhotoOutput()
    guard s.canAddOutput(out) else { fail("Can't take photos with \(cam.localizedName).") }
    s.addOutput(out)
    if #available(macOS 13.0, *), let best = cam.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width * $0.height < $1.width * $1.height }) {
        out.maxPhotoDimensions = best
    }
    s.commitConfiguration()
    s.startRunning()
    settle(3) // the iPhone's camera adjusts exposure and focus after it starts
    var photo: Data?
    var dark = false
    for attempt in 0..<3 {
        if attempt > 0 { settle(2) }
        let taker = PhotoTaker()
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        if #available(macOS 13.0, *) { settings.maxPhotoDimensions = out.maxPhotoDimensions }
        out.capturePhoto(with: settings, delegate: taker)
        guard wait(taker.done, seconds: 30) else { s.stopRunning(); fail("\(cam.localizedName) took no photo within 30 s. Keep the iPhone locked and still.") }
        if let e = taker.error { s.stopRunning(); fail("The photo failed: \(e.localizedDescription)") }
        guard let d = taker.data else { s.stopRunning(); fail("The photo came back empty.") }
        photo = d
        dark = isMostlyDark(d)
        if !dark { break }
    }
    s.stopRunning()
    guard let data = photo else { fail("The photo came back empty.") }
    do { try data.write(to: URL(fileURLWithPath: file)) } catch { fail("Couldn't save \(file): \(error.localizedDescription)") }
    var reply: [String: Any] = ["ok": true, "file": file, "device": cam.localizedName, "bytes": data.count]
    if dark { reply["warning"] = "The photo is almost all black after three tries: the iPhone's camera may be face down, covered, or in a dark place." }
    finish(reply)

case "video":
    guard let file = opt("--file"), let seconds = opt("--seconds").flatMap(Double.init), seconds > 0 else { fail("--file and --seconds are required") }
    requireAccess(.video)
    guard let cam = pickVideo(deskView: args.contains("--desk-view")) else { fail(notFound) }
    var inputs = [cam]
    if !args.contains("--no-audio") {
        requireAccess(.audio)
        if let mic = audioDevices().first(where: { $0.localizedName.lowercased().contains(cam.localizedName.lowercased().replacingOccurrences(of: " camera", with: "")) }) ?? audioDevices().first {
            inputs.append(mic)
        }
    }
    let s = session(with: inputs)
    let out = AVCaptureMovieFileOutput()
    guard s.canAddOutput(out) else { fail("Can't record video with \(cam.localizedName).") }
    s.addOutput(out)
    s.commitConfiguration()
    s.startRunning()
    settle(1)
    let rec = Recorder()
    try? FileManager.default.removeItem(atPath: file)
    out.startRecording(to: URL(fileURLWithPath: file), recordingDelegate: rec)
    settle(seconds)
    out.stopRecording()
    guard wait(rec.done, seconds: 30) else { s.stopRunning(); fail("The recording didn't finish.") }
    s.stopRunning()
    if let e = rec.error as NSError?, !FileManager.default.fileExists(atPath: file) { fail("The recording failed: \(e.localizedDescription)") }
    finish(["ok": true, "file": file, "device": cam.localizedName, "seconds": seconds, "audio": inputs.count > 1])

case "audio":
    guard let file = opt("--file"), let seconds = opt("--seconds").flatMap(Double.init), seconds > 0 else { fail("--file and --seconds are required") }
    requireAccess(.audio)
    guard let mic = pickAudio() else { fail(notFound.replacingOccurrences(of: "camera", with: "microphone")) }
    let s = session(with: [mic])
    let out = AVCaptureAudioFileOutput()
    guard s.canAddOutput(out) else { fail("Can't record from \(mic.localizedName).") }
    s.addOutput(out)
    s.commitConfiguration()
    s.startRunning()
    let rec = Recorder()
    try? FileManager.default.removeItem(atPath: file)
    out.startRecording(to: URL(fileURLWithPath: file), outputFileType: .m4a, recordingDelegate: rec)
    settle(seconds)
    out.stopRecording()
    guard wait(rec.done, seconds: 30) else { s.stopRunning(); fail("The recording didn't finish.") }
    s.stopRunning()
    if let e = rec.error as NSError?, !FileManager.default.fileExists(atPath: file) { fail("The recording failed: \(e.localizedDescription)") }
    finish(["ok": true, "file": file, "device": mic.localizedName, "seconds": seconds])

case "--version":
    finish(["ok": true, "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"])

default:
    fail("Unknown command \(command). Use list, photo, video or audio.")
}
