import Foundation

// MARK: - Tool model

public struct ToolDefinition: Sendable {
    public var name: String
    public var title: String?
    public var description: String
    public var inputSchema: JSONValue
    public var readOnly: Bool

    public init(name: String, title: String? = nil, description: String, inputSchema: JSONValue, readOnly: Bool = false) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.readOnly = readOnly
    }

    public var json: JSONValue {
        var o: [String: JSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": .object([
                "readOnlyHint": .bool(readOnly),
                "destructiveHint": .bool(false),
                "openWorldHint": .bool(false),
            ]),
        ]
        if let title { o["title"] = .string(title) }
        return .object(o)
    }
}

public enum ToolContent: Sendable, Equatable {
    case text(String)
    case image(data: Data, mimeType: String)

    public var json: JSONValue {
        switch self {
        case .text(let t):
            return ["type": "text", "text": .string(t)]
        case .image(let data, let mime):
            return ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mime)]
        }
    }
}

public struct ToolResult: Sendable, Equatable {
    public var content: [ToolContent]
    public var isError: Bool

    public init(content: [ToolContent], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ s: String) -> ToolResult { ToolResult(content: [.text(s)]) }
    public static func error(_ s: String) -> ToolResult { ToolResult(content: [.text(s)], isError: true) }

    public var json: JSONValue {
        ["content": .array(content.map(\.json)), "isError": .bool(isError)]
    }
}

/// Supplies the tools a server exposes and runs them.
public protocol ToolProvider: AnyObject {
    var tools: [ToolDefinition] { get }
    func call(name: String, arguments: [String: JSONValue]) async -> ToolResult
}

// MARK: - Server

/// A minimal MCP server speaking JSON-RPC 2.0, one message per line (the stdio transport).
public final class MCPServer {
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public let name: String
    public let version: String
    public let instructions: String?
    public let provider: ToolProvider
    public private(set) var negotiatedProtocolVersion: String?
    public var log: (String) -> Void = { msg in
        try? FileHandle.standardError.write(contentsOf: Data((msg + "\n").utf8))
    }

    public init(name: String, version: String, instructions: String? = nil, provider: ToolProvider) {
        self.name = name
        self.version = version
        self.instructions = instructions
        self.provider = provider
    }

    /// Handles one line of input and returns the line to write back, or nil when nothing is owed.
    public func handle(line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let message: JSONValue
        do {
            message = try JSONValue.parse(trimmed)
        } catch {
            return Self.errorResponse(id: .null, code: -32700, message: "Parse error").jsonString()
        }
        if case .array(let batch) = message {
            if batch.isEmpty {
                return Self.errorResponse(id: .null, code: -32600, message: "Invalid Request").jsonString()
            }
            var responses: [JSONValue] = []
            for item in batch {
                if let r = await handle(message: item) { responses.append(r) }
            }
            return responses.isEmpty ? nil : JSONValue.array(responses).jsonString()
        }
        return await handle(message: message)?.jsonString()
    }

    func handle(message: JSONValue) async -> JSONValue? {
        guard case .object(let obj) = message else {
            return Self.errorResponse(id: .null, code: -32600, message: "Invalid Request")
        }
        guard let method = obj["method"]?.stringValue else {
            // A response from the client (this server never sends requests): nothing to answer.
            if obj["result"] != nil || obj["error"] != nil { return nil }
            return Self.errorResponse(id: obj["id"] ?? .null, code: -32600, message: "Invalid Request")
        }
        // Notifications carry no id and never get a response.
        guard let id = obj["id"] else { return nil }
        let params = obj["params"]?.objectValue ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue
            let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? Self.supportedProtocolVersions[0]
            negotiatedProtocolVersion = version
            var result: [String: JSONValue] = [
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": .string(name), "version": .string(self.version)],
            ]
            if let instructions { result["instructions"] = .string(instructions) }
            return Self.response(id: id, result: .object(result))
        case "ping":
            return Self.response(id: id, result: .object([:]))
        case "tools/list":
            return Self.response(id: id, result: ["tools": .array(provider.tools.map(\.json))])
        case "tools/call":
            guard let toolName = params["name"]?.stringValue else {
                return Self.errorResponse(id: id, code: -32602, message: "Missing tool name")
            }
            guard provider.tools.contains(where: { $0.name == toolName }) else {
                return Self.errorResponse(id: id, code: -32602, message: "Unknown tool: \(toolName)")
            }
            let args = params["arguments"]?.objectValue ?? [:]
            log("tools/call \(toolName)")
            let result = await provider.call(name: toolName, arguments: args)
            return Self.response(id: id, result: result.json)
        case "resources/list":
            return Self.response(id: id, result: ["resources": []])
        case "resources/templates/list":
            return Self.response(id: id, result: ["resourceTemplates": []])
        case "prompts/list":
            return Self.response(id: id, result: ["prompts": []])
        default:
            return Self.errorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    static func response(id: JSONValue, result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func errorResponse(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }

    /// Reads newline-delimited JSON-RPC from stdin on a background thread and answers on stdout,
    /// one message at a time, until stdin closes. The main thread stays free for AppKit and
    /// ScreenCaptureKit callbacks.
    public func runStdio() async {
        let lines = AsyncStream<String> { continuation in
            let thread = Thread {
                while let line = readLine(strippingNewline: true) {
                    continuation.yield(line)
                }
                continuation.finish()
            }
            thread.name = "mcp-stdin"
            thread.start()
        }
        for await line in lines {
            if let out = await handle(line: line) {
                try? FileHandle.standardOutput.write(contentsOf: Data((out + "\n").utf8))
            }
        }
    }
}
