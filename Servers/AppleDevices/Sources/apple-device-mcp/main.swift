import DeviceHubKit
import Foundation
import IPhoneKit
import MCPKit

let usage = """
apple-device-mcp \(Version.current): one MCP server that sees and controls every Apple device paired
with this Mac (iPhone, iPad, Apple TV, Apple Watch, Vision Pro, HomeView) and booted simulators, natively through the
CoreDevice developer services Xcode 27's Device Hub uses, with fallbacks: WebDriverAgent on iPhone
and iPad, QuickTime-style capture for any screen macOS offers, and the Apple TV's Remote protocol.

Usage:
  apple-device-mcp                 Run the MCP server on stdio (what Claude Code starts).
  apple-device-mcp doctor          List devices and the routes each offers.
  apple-device-mcp mac-login HOST [USER] [--password-stdin]
                                   Save a remote Mac's account in the Keychain for remote_mac.
  apple-device-mcp self-check      Try every route to an iPhone or iPad (use --device to pick one).
  apple-device-mcp --version
  apple-device-mcp --help

Options (or environment variables):
  --device NAME_OR_ID              APPLE_DEVICE_MCP_DEVICE      default device (default: the only one)
  --backend auto|coredevice|wda    APPLE_DEVICE_MCP_BACKEND     iPhone/iPad touch route
  --wda-url URL                    APPLE_DEVICE_MCP_WDA_URL     WebDriverAgent address
                                   APPLE_DEVICE_MCP_WDA_BUNDLE_ID
  --scale N                        APPLE_DEVICE_MCP_SCALE       screenshot pixels per point (default 2)
  --no-appletv-helper              APPLE_DEVICE_MCP_APPLETV_HELPER=off   leave out the appletv_* tools
                                   APPLE_DEVICE_MCP_SIMULATORS=off      leave out booted simulators
                                   APPLE_DEVICE_MCP_DATA        state folder (default
                                   ~/Library/Application Support/apple-device-mcp)

Add to Claude Code:
  claude mcp add apple-devices -- /usr/local/bin/apple-device-mcp

"""

setvbuf(stdout, nil, _IONBF, 0)
// A closed pipe (a child that quit, a client that left) is an error to handle, not a reason to end.
signal(SIGPIPE, SIG_IGN)

func printErr(_ s: String) {
    try? FileHandle.standardError.write(contentsOf: Data((s + "\n").utf8))
}

// APPLE_DEVICE_MCP_* settings, with the iPhone server's IPHONE_MCP_* names still understood.
var env = ProcessInfo.processInfo.environment
for key in ["BACKEND", "WDA_URL", "WDA_BUNDLE_ID", "DEVICE", "SCALE", "MAX_DIMENSION"] {
    if let v = env["APPLE_DEVICE_MCP_\(key)"] { env["IPHONE_MCP_\(key)"] = v }
}
var config = ServerConfig.fromEnvironment(env)
var command = "serve"
var useHelper = (env["APPLE_DEVICE_MCP_APPLETV_HELPER"] ?? "").lowercased() != "off"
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
    case "mac-login":
        // Asks for a remote Mac's account in Terminal and keeps it in this Mac's Keychain, so the
        // password never passes through the MCP client.
        guard let host = argv.first else {
            printErr("Usage: apple-device-mcp mac-login HOST [USER]")
            exit(64)
        }
        let fromStdin = argv.contains("--password-stdin")
        let rest = argv.dropFirst().filter { $0 != "--password-stdin" }
        let user: String
        if let u = rest.first {
            user = u
        } else {
            print("User name on \(host): ", terminator: "")
            user = readLine() ?? ""
        }
        let typed = fromStdin ? readLine(strippingNewline: true) : getpass("Password for \(user) on \(host): ").map { String(cString: $0) }
        guard let pass = typed, !user.isEmpty, !pass.isEmpty else {
            printErr("No user name or password given.")
            exit(64)
        }
        do {
            let (h, port) = RemoteMacs.split(host)
            let c = RFBClient(host: h, port: port)
            try c.connect(.init(user: user, password: pass))
            c.close()
            try RemoteMacs.saveCredentials(host: h, user: user, password: pass)
            print("Signed in to \(c.name.isEmpty ? host : c.name) (\(c.width)x\(c.height)) and saved the sign-in in the Keychain.")
            exit(0)
        } catch {
            printErr(String(describing: error))
            exit(1)
        }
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
    case "--no-appletv-helper":
        useHelper = false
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

// APPLE_DEVICE_MCP_TEST_CRASH=1 adds a tool that crashes the process, for the tests that
// check the supervisor survives it.
final class CrashTestProvider: ToolProvider {
    let inner: ToolProvider
    init(_ inner: ToolProvider) { self.inner = inner }
    var tools: [ToolDefinition] {
        inner.tools + [ToolDefinition(name: "debug_crash", title: "Crash (test)", description: "Ends the worker process, to test that the server survives.",
                                      inputSchema: ["type": "object", "properties": [:]])]
    }
    func call(name: String, arguments: [String: JSONValue]) async -> ToolResult {
        if name == "debug_crash" { abort() }
        return await inner.call(name: name, arguments: arguments)
    }
}

// The MCP server Claude Code talks to supervises a worker (this same program) that does the
// device work, so a crash in a private framework or device service ends only the worker.
let isWorker = env["APPLE_DEVICE_MCP_WORKER"] == "1"
if command == "serve" && !isWorker && (env["APPLE_DEVICE_MCP_SUPERVISE"] ?? "").lowercased() != "off" {
    let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let log = LogFile(url: AppPaths.logFile(env: env))
    log.line("apple-device-mcp \(Version.current) starting (pid \(getpid()))")
    let supervisor = Supervisor(executable: exe, arguments: Array(CommandLine.arguments.dropFirst()),
                                environment: ["APPLE_DEVICE_MCP_WORKER": "1"], log: log)
    let server = MCPServer(name: "apple-device-mcp", version: Version.current, instructions: FleetTools.instructions, provider: supervisor)
    printErr("apple-device-mcp \(Version.current) ready (log: \(log.url.path))")
    await server.runStdio()
    supervisor.worker.stop()
    exit(0)
}

let helper = useHelper ? ChildMCP(executable: ChildMCP.defaultAppleTVHelper(env: env), prefix: "appletv_") : nil
// APPLE_DEVICE_MCP_XCRUN points at another xcrun (the tests' stand-in for devicectl).
let xcrun = env["APPLE_DEVICE_MCP_XCRUN"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin/xcrun"
let simulators = (env["APPLE_DEVICE_MCP_SIMULATORS"] ?? "").lowercased() != "off"
let fleet = FleetTools(config: config, devicectl: Devicectl(xcrun: xcrun), appleTV: helper,
                       simctl: simulators ? Simctl(xcrun: xcrun) : nil)

switch command {
case "probe":
    // Checks the CoreDevice plumbing without a device: loads Xcode's private functions and asks
    // CoreDeviceService for an input socket to a device that doesn't exist.
    print("CoreDevice framework usable: \(CoreDeviceDriver.frameworkAvailable)")
    guard CoreDeviceDriver.frameworkAvailable else { exit(2) }
    do {
        _ = try CoreDeviceHIDSocket(deviceIdentifier: UUID().uuidString, feature: CoreDeviceHIDWire.digitizerFeature)
        print("Unexpected: a socket opened for a made-up device.")
        exit(1)
    } catch let e as CoreDeviceServiceError {
        print("CoreDeviceService answered: \(e)")
        do {
            _ = try CoreDeviceRequests.action("com.apple.coredevice.action.displayinfo", deviceIdentifier: UUID().uuidString, input: [:], timeout: 20)
            print("Unexpected: an action ran on a made-up device.")
        } catch {
            print("CoreDeviceService action answered: \(error)")
        }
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
    print("apple-device-mcp \(Version.current) self-check")
    var args: [String: JSONValue] = [:]
    if let d = config.defaultDevice { args["device"] = .string(d) }
    let r = await fleet.call(name: "self_check", arguments: args)
    for case let .text(t) in r.content { print(t) }
    exit(r.isError ? 1 : 0)
case "doctor":
    print("apple-device-mcp \(Version.current)")
    // Bring up the developer link of paired devices that have it down (an idle Apple TV), so
    // their full feature list shows.
    for d in (try? fleet.router.devices(fresh: true)) ?? [] where !d.isSimulator && !d.isConnected {
        printErr("Connecting to \(d.name)...")
        _ = fleet.router.connectIfNeeded(d)
    }
    let r = await fleet.call(name: "list_devices", arguments: ["include_capture": true])
    for case let .text(t) in r.content { print(t) }
    if let helper {
        let n = helper.tools().count
        print(n > 0 ? "Apple TV helper: \(n) tools from \(helper.executable)" : "Apple TV helper: unavailable (\(helper.lastError ?? helper.executable))")
        // No Apple TV among Xcode's devices: say whether one is on the network and how to pair it.
        let listed = r.content.contains { if case let .text(t) = $0 { return t.contains("\"tvOS\"") }; return false }
        if n > 0 && !listed {
            let found = helper.call("discover", arguments: ["timeout": 5], timeout: 30)
            var names: [String] = []
            for case let .text(t) in found.content {
                if let v = try? JSONValue.parse(Data(t.utf8)) {
                    for tv in v["devices"]?.arrayValue ?? v.arrayValue ?? [] { let kind = ((tv["os"]?.stringValue ?? "") + " " + (tv["model"]?.stringValue ?? "")).lowercased()
                        if kind.contains("tv"), let nm = tv["name"]?.stringValue { names.append(nm) } }
                }
            }
            print(names.isEmpty
                  ? "No Apple TV is paired with Xcode, and none answered on the network."
                  : "On the network but not paired with Xcode: \(names.joined(separator: ", ")).")
            print("To pair an Apple TV: on the TV open Settings > Remotes and Devices > Remote App and Devices; on the Mac open Xcode > Window > Devices and Simulators, pick the Apple TV under Discovered, press Pair and type the code the TV shows. Then turn on Settings > Privacy & Security > Developer Mode on the TV and run doctor again.")
        }
    }
    exit(r.isError ? 1 : 0)
default:
    let provider: ToolProvider = env["APPLE_DEVICE_MCP_TEST_CRASH"] == "1" ? CrashTestProvider(fleet) : fleet
    let server = MCPServer(name: "apple-device-mcp", version: Version.current, instructions: FleetTools.instructions, provider: provider)
    printErr("apple-device-mcp \(Version.current) ready")
    await server.runStdio()
    helper?.stop()
    exit(0)
}
