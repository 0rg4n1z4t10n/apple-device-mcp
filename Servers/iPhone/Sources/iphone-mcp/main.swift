import Foundation
import IPhoneKit
import MCPKit

let usage = """
iphone-mcp \(Version.current): an MCP server that sees and controls your iPhone natively, through
the CoreDevice developer services that Xcode 27's Device Hub uses (nothing installed on the phone),
or Apple's XCTest UI automation (WebDriverAgent) on older setups.

Usage:
  iphone-mcp                     Run the MCP server on stdio (what Claude Code starts).
  iphone-mcp doctor              Check Xcode, paired devices and the WebDriverAgent connection.
  iphone-mcp self-check          Try every route to the phone, including whether USB capture and
                                 the iOS 27 developer connection work together over one cable.
  iphone-mcp --version
  iphone-mcp --help

Options (or environment variables):
  --backend auto|coredevice|wda  IPHONE_MCP_BACKEND        (default: auto = CoreDevice when the
                                                            Mac and phone offer it, else WebDriverAgent)
  --device NAME_OR_ID            IPHONE_MCP_DEVICE         devicectl device (default: the only iPhone)
  --wda-url URL                  IPHONE_MCP_WDA_URL        (default: found through Xcode's tunnel)
                                 IPHONE_MCP_WDA_BUNDLE_ID  (default: any *WebDriverAgentRunner*.xctrunner)
  --scale N                      IPHONE_MCP_SCALE          screenshot pixels per point (default 2)

Add to Claude Code:
  claude mcp add iphone -- /usr/local/bin/iphone-mcp

"""

setvbuf(stdout, nil, _IONBF, 0)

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
    case "probe-coredevice":
        command = "probe"
    case "avc-offer":
        // Internal: the server runs this in a child process to make a picture-stream offer.
        do {
            print(try AVCOffer.make().base64EncodedString())
            exit(0)
        } catch {
            printErr(String(describing: error))
            exit(2)
        }
    case "self-check", "selfcheck":
        command = "self-check"
    case "--backend":
        let b = value()
        guard let backend = ServerConfig.parseBackend(b) else {
            printErr("--backend must be auto, coredevice or wda.")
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
case "probe":
    // Checks the CoreDevice plumbing without a phone: loads Xcode's private functions and asks
    // CoreDeviceService for an input socket to a device that doesn't exist.
    print("CoreDevice framework usable: \(CoreDeviceDriver.frameworkAvailable)")
    guard CoreDeviceDriver.frameworkAvailable else { exit(2) }
    do {
        _ = try CoreDeviceHIDSocket(deviceIdentifier: UUID().uuidString, feature: CoreDeviceHIDWire.digitizerFeature)
        print("Unexpected: a socket opened for a made-up device.")
        exit(1)
    } catch let e as CoreDeviceServiceError {
        print("CoreDeviceService answered: \(e)")
        print("Mac IPv6 interfaces: \(TunnelAddress.localIPv6().map { "\($0.name)" }.joined(separator: " "))")
        print("Asking AVConference for a screen-sharing offer in a child process...")
        do {
            let offer = try AVCOffer.makeIsolated()
            print("AVConference screen-sharing offer: \(offer.count) bytes")
        } catch {
            print("AVConference screen-sharing offer failed: \(error)")
            exit(4)
        }
        exit(0)
    } catch {
        print("CoreDeviceService did not answer properly: \(error)")
        exit(3)
    }
case "self-check":
    print("iphone-mcp \(Version.current) self-check")
    do {
        print(try await tools.selfCheckReport())
        exit(0)
    } catch {
        print("Self-check failed: \(error)")
        exit(1)
    }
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
