import Foundation
import IPhoneKit
import MCPKit

/// The state folder: APPLE_DEVICE_MCP_DATA, else ~/Library/Application Support/apple-device-mcp.
public enum AppPaths {
    public static func dataFolder(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let p = env["APPLE_DEVICE_MCP_DATA"], !p.isEmpty { return URL(fileURLWithPath: (p as NSString).expandingTildeInPath) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("apple-device-mcp")
    }

    public static func logFile(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        dataFolder(env: env).appendingPathComponent("logs/server.log")
    }
}

/// An append-only log, trimmed to its last half when it passes 4 MB.
public final class LogFile: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private let iso = ISO8601DateFormatter()

    public init(url: URL) {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    public func write(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        if let end = try? h.seekToEnd(), end > 4_000_000, let all = try? Data(contentsOf: url) {
            try? h.truncate(atOffset: 0)
            try? h.write(contentsOf: all.suffix(2_000_000))
        }
        try? h.write(contentsOf: data)
    }

    public func line(_ s: String) {
        write(Data("\(iso.string(from: Date())) \(s)\n".utf8))
    }

    /// The last `bytes` of the log, for an error message.
    public func tail(_ bytes: Int = 1500) -> String {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: url) else { return "" }
        return String(decoding: d.suffix(bytes), as: UTF8.self)
    }
}

/// Runs the device tools in a worker process (this same program) and stays up when the worker
/// doesn't: a crash inside a private Apple framework, a device service or a helper ends only the
/// worker. The call that was running gets an error, the next call starts a new worker, and the
/// client (Claude Code) keeps its connection and tools.
public final class Supervisor: ToolProvider {
    public let worker: ChildMCP
    public let log: LogFile
    /// The longest a single call may take (screen recordings, long actions) before it is given up.
    public var callTimeout: TimeInterval = 1800
    private var known: [ToolDefinition] = []

    public init(executable: String, arguments: [String], environment: [String: String], log: LogFile) {
        self.log = log
        worker = ChildMCP(executable: executable, prefix: "", arguments: arguments, environment: environment,
                          label: "apple-device-mcp's device worker", describeAsAppleTV: false)
        worker.onStderr = { [log] d in
            FileHandle.standardError.writeQuietly(d)
            log.write(d)
        }
    }

    public var tools: [ToolDefinition] {
        let t = worker.tools()
        if !t.isEmpty { known = t; return t }
        worker.forgetTools()
        if !known.isEmpty { return known }
        return [ToolDefinition(name: "server_status", title: "Server status",
                               description: "Says why apple-device-mcp's device tools aren't available.",
                               inputSchema: ["type": "object", "properties": [:]], readOnly: true)]
    }

    public func call(name: String, arguments: [String: JSONValue]) async -> ToolResult {
        if name == "server_status" && worker.tools().isEmpty {
            worker.forgetTools()
            return .error("The device worker didn't start: \(worker.lastError ?? "no reason given"). The log is at \(log.url.path).")
        }
        log.line("call \(name)")
        let r = worker.call(name, arguments: arguments, timeout: callTimeout)
        if !r.isError { return r }
        // The worker's output closes a moment before it is seen to have exited: wait up to a
        // second for that when the error says it stopped.
        if r.textContent.contains("device worker") {
            for _ in 0..<20 where worker.lastExit == nil {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard let how = worker.lastExit, !worker.isRunning else { return r }
        log.line("worker stopped (\(how)) during \(name)")
        let crashes = Self.crashReportFolder.path
        return .error("""
            The device worker stopped while running \(name) (\(how)), so that call didn't finish. The server is still running and starts a new worker on the next call, so you can try again or try another route.
            Log: \(log.url.path). A crash report may be in \(crashes) (apple-device-mcp-*.ips).
            Last log lines:
            \(log.tail(1200))
            """)
    }

    public static var crashReportFolder: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/DiagnosticReports")
    }
}

extension FileHandle {
    /// Writes without raising when the other end has gone.
    public func writeQuietly(_ data: Data) {
        try? write(contentsOf: data)
    }
}

extension ToolResult {
    var textContent: String {
        content.compactMap { if case let .text(t) = $0 { return t }; return nil }.joined(separator: "\n")
    }
}
