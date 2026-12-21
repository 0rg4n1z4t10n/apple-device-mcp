import Foundation
import IPhoneKit
import MCPKit

let usage = """
iphone-mcp \(Version.current): an MCP server that sees and controls your iPhone from this Mac.

Usage:
  iphone-mcp                     Run the MCP server on stdio (what Claude Code starts).
  iphone-mcp doctor [--request]  Check permissions, iPhone Mirroring and paired devices.
                                 --request shows the macOS permission prompts.
  iphone-mcp --version
  iphone-mcp --help

Options (or environment variables):
  --backend auto|mirroring|wda   IPHONE_MCP_BACKEND   (default: auto = WebDriverAgent if
                                                      available, else iPhone Mirroring)
  --wda-url URL                  IPHONE_MCP_WDA_URL   (default: found through Xcode's tunnel)
  --device NAME_OR_ID            IPHONE_MCP_DEVICE    devicectl device to use
  --scale N                      IPHONE_MCP_SCALE     screenshot pixels per point (default 2)

Add to Claude Code:
  claude mcp add iphone -- /usr/local/bin/iphone-mcp

"""

func printErr(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}

var config = ServerConfig.fromEnvironment()
var command = "serve"
var requestPermissions = false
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
    case "--request":
        requestPermissions = true
    case "--backend":
        let b = value()
        guard let backend = ServerConfig.parseBackend(b) else {
            printErr("--backend must be auto, mirroring or wda.")
            exit(64)
        }
        config.backend = backend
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
    if requestPermissions { Permissions.request() }
    let app = Permissions.responsibleAppName() ?? "this terminal"
    print("iphone-mcp \(Version.current)")
    print("Permissions are checked for: \(app)")
    print("  Accessibility (taps, typing):        \(Permissions.accessibility ? "granted" : "MISSING")")
    print("  Screen Recording (screenshots):      \(Permissions.screenRecording ? "granted" : "MISSING")")
    let result = await tools.call(name: "iphone_status", arguments: [:])
    for case let .text(t) in result.content { print(t) }
    if !Permissions.accessibility || !Permissions.screenRecording {
        print("""

        Grant the missing permissions in System Settings > Privacy & Security to the app that runs
        the server (Claude, Terminal, iTerm, ...), then restart that app. `iphone-mcp doctor --request`
        shows the system prompts.
        """)
    }
    exit(0)
default:
    let server = MCPServer(name: "iphone-mcp", version: Version.current, instructions: IPhoneTools.instructions, provider: tools)
    printErr("iphone-mcp \(Version.current) ready (backend: \(config.backend.rawValue))")
    await server.runStdio()
    exit(0)
}
