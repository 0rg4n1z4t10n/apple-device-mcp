import Foundation
import IPhoneKit
import MCPKit

let usage = """
iphone-mcp \(Version.current): an MCP server that sees and controls your iPhone natively, through
Apple's XCTest UI automation (WebDriverAgent) over Xcode's device connection.

Usage:
  iphone-mcp                     Run the MCP server on stdio (what Claude Code starts).
  iphone-mcp doctor              Check Xcode, paired devices and the WebDriverAgent connection.
  iphone-mcp --version
  iphone-mcp --help

Options (or environment variables):
  --device NAME_OR_ID            IPHONE_MCP_DEVICE         devicectl device (default: the only iPhone)
  --wda-url URL                  IPHONE_MCP_WDA_URL        (default: found through Xcode's tunnel)
                                 IPHONE_MCP_WDA_BUNDLE_ID  (default: any *WebDriverAgentRunner*.xctrunner)
  --scale N                      IPHONE_MCP_SCALE          screenshot pixels per point (default 2)

Add to Claude Code:
  claude mcp add iphone -- /usr/local/bin/iphone-mcp

"""

func printErr(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

var config = ServerConfig.fromEnvironment()
var command = "serve"
var argv = Array(CommandLine.arguments.dropFirst())
while !argv.isEmpty {
    let a = argv.removeFirst()
    func value() -> String {
        guard !argv.isEmpty else {
            printErr("Missing value for \(a).")
            exit(64)
        }
        return argv.removeFirst()
    }
    switch a {
    case "--version", "-v":
        print(Version.current)
        exit(0)
    case "--help", "-h", "help":
        print(usage)
        exit(0)
    case "doctor":
        command = "doctor"
    case "--wda-url":
        let u = value()
        guard let url = ServerConfig.parseURL(u) else {
            printErr("Bad URL \(u). Use something like http://127.0.0.1:8100.")
            exit(64)
        }
        config.wdaURL = url
    case "--device":
        config.defaultDevice = value()
    case "--scale":
        guard let s = Double(value()), s > 0 else {
            printErr("--scale needs a number.")
            exit(64)
        }
        config.defaultScale = min(s, 3)
    default:
        printErr("Unknown argument \(a).\n\n\(usage)")
        exit(64)
    }
}

let tools = IPhoneTools(config: config)

switch command {
case "doctor":
    print("iphone-mcp \(Version.current)")
    let result = await tools.call(name: "iphone_status", arguments: [:])
    for case let .text(t) in result.content { print(t) }
    exit(result.isError ? 1 : 0)
default:
    let server = MCPServer(name: "iphone-mcp", version: Version.current, instructions: IPhoneTools.instructions, provider: tools)
    printErr("iphone-mcp \(Version.current) ready")
    await server.runStdio()
    exit(0)
}
