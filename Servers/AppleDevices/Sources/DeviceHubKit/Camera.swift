import Foundation
import ImageIO
import IPhoneKit
import MCPKit

/// The iPhone's camera and microphone through Continuity Camera, used by the AppleDeviceCamera app
/// that the package installs beside the server (it holds the camera and microphone permission).
public enum ContinuityCamera {
    public static func app(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let p = env["APPLE_DEVICE_MCP_CAMERA_APP"], !p.isEmpty { return p }
        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath()
        let beside = exe.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("lib/apple-device-mcp/AppleDeviceCamera.app").path
        if FileManager.default.fileExists(atPath: beside) { return beside }
        return "/usr/local/lib/apple-device-mcp/AppleDeviceCamera.app"
    }

    /// Runs the app with a command and returns the JSON it writes. An app that ends without an
    /// answer (as when macOS has just asked for camera access) is started once more.
    public static func run(_ command: [String], timeout: TimeInterval) throws -> JSONValue {
        do {
            return try runOnce(command, timeout: timeout)
        } catch let e as ToolError where e.message.hasPrefix("The Continuity Camera app gave no answer") {
            Thread.sleep(forTimeInterval: 1)
            do {
                return try runOnce(command, timeout: timeout)
            } catch let again as ToolError where again.message.hasPrefix("The Continuity Camera app gave no answer") {
                throw ToolError(again.message + " If macOS asked to allow the camera or microphone for AppleDeviceCamera, allow it in System Settings > Privacy & Security, then try again.")
            }
        }
    }

    static func runOnce(_ command: [String], timeout: TimeInterval) throws -> JSONValue {
        let path = app()
        guard FileManager.default.fileExists(atPath: path) else {
            throw ToolError("The Continuity Camera app isn't installed at \(path). Reinstall the apple-device-mcp package.")
        }
        let result = FileManager.default.temporaryDirectory.appendingPathComponent("apple-device-camera-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: result) }
        // Started through Launch Services, so macOS asks for and remembers the camera and microphone
        // permission for the app rather than for whatever started this server.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-W", "-g", "-n", "-a", path, "--args"] + command + ["--result", result.path]
        p.standardOutput = FileHandle.nullDevice
        let err = Pipe()
        p.standardError = err
        try p.run()
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if p.isRunning {
            p.terminate()
            throw ToolError("The Continuity Camera app didn't finish within \(Int(timeout)) s. If macOS is asking to allow the camera or microphone, allow it and try again.")
        }
        guard let data = try? Data(contentsOf: result), let j = try? JSONValue.parse(data) else {
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw ToolError("The Continuity Camera app gave no answer. \(e.prefix(400))")
        }
        if j["ok"]?.boolValue != true { throw ToolError(j["error"]?.stringValue ?? "The Continuity Camera app failed.") }
        return j
    }
}

extension FleetTools {
    /// A JPEG of at most 2048 pixels on its long side, for showing a full-size photo in a reply.
    static func preview(_ path: String) -> Data? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                      kCGImageSourceThumbnailMaxPixelSize: 2048,
                                                                      kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// The lock state devicectl reports, when it reports one: true when locked.
    func isLocked(_ d: DeviceInfo) -> Bool? { devicectl.isLocked(device: d) }

    func camera(_ args: Args) async throws -> ToolResult {
        let action = (try args.string("action") ?? "list").lowercased()
        if action == "list" {
            return .text(try ContinuityCamera.run(["list"], timeout: 60).jsonString(pretty: true))
        }
        guard ["photo", "video", "audio"].contains(action) else { throw ToolError("action must be list, photo, video or audio.") }
        // Continuity Camera only works while the iPhone is locked, and not alongside Device Hub
        // control: end that control, and lock the phone if it is unlocked (unless told not to).
        var notes: [String] = []
        var name = try args.string("camera")
        let lockFirst = try args.bool("lock") ?? true
        let deviceArg = try args.string("device")
        if let query = deviceArg ?? (name == nil ? "iOS" : nil), let d = try? router.resolve(query), d.devicePlatform == .iOS {
            name = name ?? d.name
            if !d.isSimulator {
                let tools = touchTools(for: d)
                if lockFirst, isLocked(d) == false {
                    let said = await tools.lockPhone() ?? "\(d.name) couldn't be locked through Device Hub."
                    notes.append(said.hasPrefix("Locked") ? "\(said) Continuity Camera needs it locked; unlock it to control it through Device Hub again." : "\(said) Continuity Camera may not find it until it is locked.")
                }
                tools.releaseControl()
            }
        }
        let seconds = min(max(try args.double("seconds") ?? 5, 1), 600)
        let ext = action == "photo" ? "jpg" : action == "video" ? "mov" : "m4a"
        let path: String
        if let p = try args.string("path") {
            path = (p as NSString).expandingTildeInPath
        } else {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(action == "photo" ? "Pictures/apple-device-mcp" : "Movies/apple-device-mcp")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            path = dir.appendingPathComponent("\(name ?? "iPhone") \(action) \(f.string(from: Date())).\(ext)").path
        }
        var cmd = [action, "--file", path]
        if let name { cmd += ["--device", name] }
        if action != "photo" { cmd += ["--seconds", String(seconds)] }
        let deskView = try args.bool("desk_view") ?? false
        let withAudio = try args.bool("audio") ?? true
        if deskView && action != "audio" { cmd.append("--desk-view") }
        if action == "video" && !withAudio { cmd.append("--no-audio") }
        let j = try ContinuityCamera.run(cmd, timeout: (action == "photo" ? 0 : seconds) + 120)
        var content: [ToolContent] = []
        if action == "photo", let preview = Self.preview(path) {
            content.append(.image(data: preview, mimeType: "image/jpeg"))
        }
        content.append(.text(([j.jsonString(pretty: true)] + notes).joined(separator: "\n")))
        return ToolResult(content: content)
    }
}
