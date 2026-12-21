import XCTest
@testable import MCPKit

final class EchoProvider: ToolProvider {
    var calls: [(String, [String: JSONValue])] = []
    let tools = [
        ToolDefinition(name: "echo", description: "Echoes text", inputSchema: ["type": "object", "properties": ["text": ["type": "string"]]], readOnly: true),
    ]

    func call(name: String, arguments: [String: JSONValue]) async -> ToolResult {
        calls.append((name, arguments))
        return .text(arguments["text"]?.stringValue ?? "")
    }
}

final class MCPServerTests: XCTestCase {
    func makeServer() -> (MCPServer, EchoProvider) {
        let p = EchoProvider()
        let s = MCPServer(name: "test", version: "1.2.3", instructions: "Be nice", provider: p)
        s.log = { _ in }
        return (s, p)
    }

    func send(_ server: MCPServer, _ line: String) async throws -> JSONValue? {
        guard let out = await server.handle(line: line) else { return nil }
        XCTAssertFalse(out.contains("\n"), "stdio messages must be one line")
        return try JSONValue.parse(out)
    }

    func testInitializeNegotiatesRequestedVersion() async throws {
        let (s, _) = makeServer()
        let r = try await send(s, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"c","version":"1"}}}"#)
        XCTAssertEqual(r?["id"], .int(1))
        XCTAssertEqual(r?["result"]?["protocolVersion"], "2025-03-26")
        XCTAssertEqual(r?["result"]?["serverInfo"]?["name"], "test")
        XCTAssertEqual(r?["result"]?["serverInfo"]?["version"], "1.2.3")
        XCTAssertEqual(r?["result"]?["instructions"], "Be nice")
        XCTAssertNotNil(r?["result"]?["capabilities"]?["tools"])
    }

    func testInitializeUnknownVersionFallsBackToLatest() async throws {
        let (s, _) = makeServer()
        let r = try await send(s, #"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        XCTAssertEqual(r?["id"], "a")
        XCTAssertEqual(r?["result"]?["protocolVersion"]?.stringValue, MCPServer.supportedProtocolVersions[0])
    }

    func testNotificationsGetNoResponse() async throws {
        let (s, _) = makeServer()
        let r = try await send(s, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(r)
    }

    func testToolsListAndCall() async throws {
        let (s, p) = makeServer()
        let list = try await send(s, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        XCTAssertEqual(list?["result"]?["tools"]?.arrayValue?.first?["name"], "echo")
        XCTAssertEqual(list?["result"]?["tools"]?.arrayValue?.first?["annotations"]?["readOnlyHint"], true)

        let call = try await send(s, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"text":"hi"}}}"#)
        XCTAssertEqual(call?["result"]?["content"]?.arrayValue?.first?["text"], "hi")
        XCTAssertEqual(call?["result"]?["isError"], false)
        XCTAssertEqual(p.calls.count, 1)
    }

    func testUnknownToolAndMethod() async throws {
        let (s, _) = makeServer()
        let t = try await send(s, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"nope"}}"#)
        XCTAssertEqual(t?["error"]?["code"], .int(-32602))
        let m = try await send(s, #"{"jsonrpc":"2.0","id":5,"method":"bogus"}"#)
        XCTAssertEqual(m?["error"]?["code"], .int(-32601))
    }

    func testParseErrorAndPing() async throws {
        let (s, _) = makeServer()
        let bad = try await send(s, "{not json")
        XCTAssertEqual(bad?["error"]?["code"], .int(-32700))
        let ping = try await send(s, #"{"jsonrpc":"2.0","id":6,"method":"ping"}"#)
        XCTAssertEqual(ping?["result"], .object([:]))
        let empty = try await send(s, "   ")
        XCTAssertNil(empty)
    }

    func testBatch() async throws {
        let (s, _) = makeServer()
        let r = try await send(s, #"[{"jsonrpc":"2.0","id":7,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"}]"#)
        XCTAssertEqual(r?.arrayValue?.count, 1)
        XCTAssertEqual(r?.arrayValue?.first?["id"], .int(7))
    }

    func testImageContentIsBase64() {
        let c = ToolContent.image(data: Data([1, 2, 3]), mimeType: "image/png").json
        XCTAssertEqual(c["type"], "image")
        XCTAssertEqual(c["data"], "AQID")
        XCTAssertEqual(c["mimeType"], "image/png")
    }
}

final class JSONValueTests: XCTestCase {
    func testRoundTripKeepsIntegers() throws {
        let v = try JSONValue.parse(#"{"a":1,"b":1.5,"c":[true,null,"x"]}"#)
        XCTAssertEqual(v["a"], .int(1))
        XCTAssertEqual(v["b"], .double(1.5))
        XCTAssertEqual(v.jsonString(), #"{"a":1,"b":1.5,"c":[true,null,"x"]}"#)
    }

    func testAccessors() {
        XCTAssertEqual(JSONValue.string("2.5").doubleValue, 2.5)
        XCTAssertEqual(JSONValue.double(3).intValue, 3)
        XCTAssertNil(JSONValue.double(3.2).intValue)
        XCTAssertEqual(JSONValue.string("yes").boolValue, true)
        XCTAssertEqual(JSONValue.string("/a/b").jsonString(), #""/a/b""#)
    }
}
