import Foundation
import IPhoneKit
import MCPKit

/// Another MCP server run as a child process over stdio, whose tools this server offers under a
/// prefix. Used for the Apple TV helper (Remote protocol through pyatv, QuickTime-style wireless
/// capture, and the developer tunnel through pymobiledevice3), which is Python and runs as separate processes.
public final class ChildMCP {
    public let executable: String
    public let prefix: String
    /// Arguments and extra environment for the child.
    public let arguments: [String]
    public let environment: [String: String]
    /// How messages name the child ("The Apple TV helper").
    public let label: String
    /// Whether tool titles and descriptions say they come from the Apple TV helper.
    public let describeAsAppleTV: Bool
    /// Where the child's stderr goes; the parent's stderr when nil.
    public var onStderr: ((Data) -> Void)?
    private var exitNote: String?
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextID = 1
    private var pending: [Int: (JSONValue) -> Void] = [:]
    private var cachedTools: [ToolDefinition]?
    private var startError: String?
    private var buffer = Data()

    public init(executable: String, prefix: String, arguments: [String] = [], environment: [String: String] = [:],
                label: String = "The Apple TV helper", describeAsAppleTV: Bool = true) {
        self.executable = executable
        self.prefix = prefix
        self.arguments = arguments
        self.environment = environment
        self.label = label
        self.describeAsAppleTV = describeAsAppleTV
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning == true
    }

    /// How the child last ended ("signal 11", "exit status 1"), nil while it hasn't.
    public var lastExit: String? {
        lock.lock(); defer { lock.unlock() }
        return exitNote
    }

    public var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executable) }

    /// The default location of the Apple TV helper, installed by the package.
    public static func defaultAppleTVHelper(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let p = env["APPLE_DEVICE_MCP_APPLETV_HELPER"], !p.isEmpty { return p }
        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath()
        let besideBinary = exe.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("lib/apple-device-mcp/appletv/appletv-mcp").path
        if FileManager.default.isExecutableFile(atPath: besideBinary) { return besideBinary }
        return "/usr/local/lib/apple-device-mcp/appletv/appletv-mcp"
    }

    func start() throws {
        if process?.isRunning == true { return }
        guard isInstalled else { throw ToolError("\(label) isn't installed at \(executable). Reinstall the apple-device-mcp package.") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        if !environment.isEmpty {
            p.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        if let onStderr {
            let errPipe = Pipe()
            p.standardError = errPipe
            errPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; return }
                onStderr(d)
            }
        } else {
            p.standardError = FileHandle.standardError
        }
        let label = self.label
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { self?.failAll("\(label) stopped."); h.readabilityHandler = nil; return }
            self?.consume(d)
        }
        p.terminationHandler = { [weak self] proc in
            let how = proc.terminationReason == .uncaughtSignal ? "signal \(proc.terminationStatus)" : "exit status \(proc.terminationStatus)"
            self?.lock.lock(); self?.exitNote = how; self?.lock.unlock()
            self?.failAll("\(label) stopped (\(how)).")
        }
        lock.lock(); buffer = Data(); exitNote = nil; lock.unlock()
        try p.run()
        process = p
        stdinHandle = inPipe.fileHandleForWriting
        _ = try requestSync("initialize", params: [
            "protocolVersion": "2025-06-18",
            "capabilities": [:],
            "clientInfo": ["name": "apple-device-mcp", "version": .string(Version.current)],
        ], timeout: 60)
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    private func consume(_ d: Data) {
        lock.lock()
        buffer.append(d)
        var lines: [Data] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer[buffer.startIndex..<nl])
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        for line in lines {
            guard let msg = try? JSONValue.parse(line), let id = msg["id"]?.intValue else { continue }
            lock.lock()
            let cb = pending.removeValue(forKey: id)
            lock.unlock()
            cb?(msg)
        }
    }

    private func failAll(_ why: String) {
        lock.lock()
        let all = pending
        pending.removeAll()
        lock.unlock()
        for (_, cb) in all { cb(["error": ["code": -32000, "message": .string(why)]]) }
    }

    private func send(_ msg: JSONValue) throws {
        guard let h = stdinHandle, process?.isRunning == true else { throw ToolError("\(label) isn't running.") }
        // The throwing write: the old one raises an Objective-C exception, which ends this
        // process, when the child has gone.
        do {
            try h.write(contentsOf: Data((msg.jsonString() + "\n").utf8))
        } catch {
            throw ToolError("\(label) stopped: \(error.localizedDescription)")
        }
    }

    private final class Box: @unchecked Sendable { var value: JSONValue? }

    func requestSync(_ method: String, params: JSONValue, timeout: TimeInterval) throws -> JSONValue {
        let sem = DispatchSemaphore(value: 0)
        let box = Box()
        lock.lock()
        let id = nextID
        nextID += 1
        pending[id] = { v in box.value = v; sem.signal() }
        lock.unlock()
        try send(["jsonrpc": "2.0", "id": .int(id), "method": .string(method), "params": params])
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock(); pending.removeValue(forKey: id); lock.unlock()
            throw ToolError("\(label) didn't answer \(method) within \(Int(timeout)) s.")
        }
        guard let reply = box.value else { throw ToolError("\(label) gave no answer.") }
        if let err = reply["error"] {
            throw ToolError("\(label): \(err["message"]?.stringValue ?? err.jsonString())")
        }
        return reply["result"] ?? .null
    }

    /// The child's tools, renamed with the prefix. Starts the child on first use; empty (with
    /// `lastError` set) when it isn't installed or won't start.
    public func tools() -> [ToolDefinition] {
        lock.lock()
        if let cachedTools { lock.unlock(); return cachedTools }
        lock.unlock()
        do {
            try start()
            let r = try requestSync("tools/list", params: [:], timeout: 60)
            let defs: [ToolDefinition] = (r["tools"]?.arrayValue ?? []).compactMap { t in
                guard let name = t["name"]?.stringValue else { return nil }
                let ro = t["annotations"]?["readOnlyHint"]?.boolValue ?? false
                guard describeAsAppleTV else {
                    return ToolDefinition(name: prefix + name, title: t["title"]?.stringValue, description: t["description"]?.stringValue ?? "",
                                          inputSchema: t["inputSchema"] ?? ["type": "object"], readOnly: ro)
                }
                return ToolDefinition(name: prefix + name, title: t["title"]?.stringValue.map { "Apple TV: \($0)" },
                                      description: "[Apple TV helper: Remote protocol, QuickTime-style capture, developer tunnel] " + (t["description"]?.stringValue ?? ""),
                                      inputSchema: t["inputSchema"] ?? ["type": "object"], readOnly: ro)
            }
            lock.lock(); cachedTools = defs; lock.unlock()
            return defs
        } catch {
            lock.lock(); startError = String(describing: error); cachedTools = []; lock.unlock()
            return []
        }
    }

    public var lastError: String? {
        lock.lock(); defer { lock.unlock() }
        return startError
    }

    /// Calls a child tool by its unprefixed name and converts its result.
    public func call(_ name: String, arguments: [String: JSONValue], timeout: TimeInterval = 180) -> ToolResult {
        do {
            try start()
            let r = try requestSync("tools/call", params: ["name": .string(name), "arguments": .object(arguments)], timeout: timeout)
            var content: [ToolContent] = []
            for c in r["content"]?.arrayValue ?? [] {
                switch c["type"]?.stringValue {
                case "text": content.append(.text(c["text"]?.stringValue ?? ""))
                case "image":
                    if let s = c["data"]?.stringValue, let d = Data(base64Encoded: s) {
                        content.append(.image(data: d, mimeType: c["mimeType"]?.stringValue ?? "image/png"))
                    }
                default: content.append(.text(c.jsonString()))
                }
            }
            if content.isEmpty, let s = r["structuredContent"] { content.append(.text(s.jsonString())) }
            return ToolResult(content: content, isError: r["isError"]?.boolValue ?? false)
        } catch let e as ToolError {
            return .error(e.message)
        } catch {
            return .error(String(describing: error))
        }
    }

    public func stop() {
        process?.terminate()
        process = nil
    }

    /// Forgets the cached tool list, so it is read again from the next child.
    public func forgetTools() {
        lock.lock(); cachedTools = nil; startError = nil; lock.unlock()
    }
}
