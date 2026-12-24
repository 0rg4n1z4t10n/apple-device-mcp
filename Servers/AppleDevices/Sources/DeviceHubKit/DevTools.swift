import Foundation
import IPhoneKit
import MCPKit

/// The Apple TV helper's developer-services process (pymobiledevice3), started for one paired
/// device through the tunnel macOS keeps for Xcode. It reads what Device Hub's own services
/// don't: the app in front and the accessibility elements.
final class DevToolsClient {
    let executable: String
    let udid: String
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var output: FileHandle?
    private var nextID = 1
    private let lock = NSLock()

    init(executable: String, udid: String) {
        self.executable = executable
        self.udid = udid
    }

    deinit { process?.terminate() }

    static func executable(besideHelper helper: String) -> String {
        URL(fileURLWithPath: helper).deletingLastPathComponent().appendingPathComponent("atv-devtools").path
    }

    var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executable) }

    private func start() throws {
        if let process, process.isRunning { return }
        guard isInstalled else { throw ToolError("The developer-services helper isn't installed at \(executable). Reinstall the apple-device-mcp package.") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.environment = ProcessInfo.processInfo.environment.merging([
            "APPLETV_MCP_TUNNEL": "native", "APPLETV_MCP_DEV_UDID": udid, "APPLE_DEVICE_MCP_DEVTOOLS_ANY_DEVICE": "1",
            "APPLETV_MCP_AUTO_MOUNT": "0",
        ]) { _, new in new }
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        process = p
        input = inPipe.fileHandleForWriting
        output = outPipe.fileHandleForReading
        buffer = Data()
    }

    func call(_ method: String, params: [String: JSONValue] = [:], timeout: TimeInterval) throws -> JSONValue {
        lock.lock(); defer { lock.unlock() }
        try start()
        let id = nextID
        nextID += 1
        let req: JSONValue = ["id": .int(id), "method": .string(method), "params": .object(params)]
        input?.write(Data((req.jsonString() + "\n").utf8))
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let msg = try? JSONValue.parse(Data(line)), msg["id"]?.intValue == id else { continue }
                if let e = msg["error"]?.stringValue { throw ToolError(e) }
                return msg["result"] ?? .null
            }
            guard let out = output, process?.isRunning == true else { break }
            let chunk = try readAvailable(out, until: deadline)
            if chunk.isEmpty, process?.isRunning != true { break }
            buffer.append(chunk)
        }
        process?.terminate()
        process = nil
        throw ToolError("The developer-services helper gave no answer to \(method) within \(Int(timeout)) s.")
    }

    private func readAvailable(_ h: FileHandle, until deadline: Date) throws -> Data {
        var pfd = pollfd(fd: h.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ms = Int32(max(0, min(1000, deadline.timeIntervalSinceNow * 1000)))
        guard poll(&pfd, 1, ms) > 0 else { return Data() }
        return h.availableData
    }
}
