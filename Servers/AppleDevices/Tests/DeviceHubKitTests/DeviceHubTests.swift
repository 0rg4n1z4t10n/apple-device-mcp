import Foundation
import XCTest
@testable import DeviceHubKit
@testable import IPhoneKit
@testable import MCPKit

/// devicectl's `list devices` answer with one device of each kind.
let fleetJSON = """
{"result":{"devices":[
  {"identifier":"PHONE-1","deviceProperties":{"name":"Pedro's iPhone","osVersionNumber":"27.2"},
   "hardwareProperties":{"udid":"00008110-AAA","platform":"iOS","deviceType":"iPhone","marketingName":"iPhone 17 Pro"},
   "connectionProperties":{"tunnelState":"connected","transportType":"wired","pairingState":"paired"},
   "capabilities":[{"featureIdentifier":"com.apple.coredevice.feature.remote.hid.digitizer","name":"Digitizer"}]},
  {"identifier":"PAD-1","deviceProperties":{"name":"Studio iPad","osVersionNumber":"27.1"},
   "hardwareProperties":{"udid":"00008120-BBB","platform":"iOS","deviceType":"iPad"},
   "connectionProperties":{"tunnelState":"disconnected","pairingState":"paired"}},
  {"identifier":"TV-1","deviceProperties":{"name":"Living Room","osVersionNumber":"27.0"},
   "hardwareProperties":{"udid":"00008301-CCC","platform":"tvOS","deviceType":"appleTV"},
   "connectionProperties":{"tunnelState":"disconnected","pairingState":"paired"}},
  {"identifier":"WATCH-1","deviceProperties":{"name":"Pedro's Watch","osVersionNumber":"27.0"},
   "hardwareProperties":{"platform":"watchOS","deviceType":"appleWatch"},
   "connectionProperties":{"pairingState":"paired"}},
  {"identifier":"VISION-1","deviceProperties":{"name":"Vision Pro","osVersionNumber":"27.0"},
   "hardwareProperties":{"platform":"xrOS","deviceType":"realityDevice"},
   "connectionProperties":{"pairingState":"paired"}}
]}}
"""

/// Answers devicectl calls from canned JSON and records every call.
final class FakeDevicectl: CommandRunner, @unchecked Sendable {
    var calls: [[String]] = []
    var answers: [String: String] = ["list devices": fleetJSON]
    func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String) {
        calls.append(arguments)
        let words = arguments.dropFirst().prefix { !$0.hasPrefix("-") }.joined(separator: " ")
        if let i = arguments.firstIndex(of: "--json-output") {
            let body = answers.first(where: { words.hasPrefix($0.key) })?.value ?? #"{"result":{}}"#
            try body.write(toFile: arguments[i + 1], atomically: true, encoding: .utf8)
        }
        return (0, "ok", "")
    }
}

final class DeviceHubTests: XCTestCase {
    func devices() throws -> [DeviceInfo] { try DevicectlParser.devices(from: Data(fleetJSON.utf8)) }

    func testPlatforms() throws {
        let d = try devices()
        XCTAssertEqual(d.map(\.devicePlatform), [.iOS, .iPadOS, .tvOS, .watchOS, .visionOS])
        XCTAssertEqual(d.map(\.devicePlatform.hasTouchScreen), [true, true, false, false, false])
        XCTAssertEqual(d[0].capabilities, ["com.apple.coredevice.feature.remote.hid.digitizer"])
        XCTAssertEqual(d[2].osMajor, 27)
        XCTAssertEqual(DevicePlatform.of(DeviceInfo(identifier: "H", name: "Kitchen", platform: "homeOS", deviceType: "homeView")), .homeView)
        XCTAssertTrue(DevicePlatform.homeView.hasTouchScreen)
        XCTAssertFalse(DevicePlatform.homeView.canRunWebDriverAgent)
    }

    func testPick() throws {
        let d = try devices()
        // Several real devices paired: with none named, nothing is picked, even if only one is
        // connected right now (a call meant for an idle Apple TV must not land on the iPhone).
        XCTAssertThrowsError(try DeviceRouter.pick(d, query: nil))
        XCTAssertEqual(try DeviceRouter.pick(d, query: "living").identifier, "TV-1")
        XCTAssertEqual(try DeviceRouter.pick(d, query: "tvOS").identifier, "TV-1")
        XCTAssertEqual(try DeviceRouter.pick(d, query: "00008120-BBB").identifier, "PAD-1")
        XCTAssertEqual(try DeviceRouter.pick(d, query: "vision").identifier, "VISION-1")
        XCTAssertThrowsError(try DeviceRouter.pick(d, query: "pedro's")) // phone and watch
        XCTAssertThrowsError(try DeviceRouter.pick(d, query: "kitchen")) { XCTAssertTrue($0 is DeviceRouter.NotFound) }
        XCTAssertThrowsError(try DeviceRouter.pick([], query: nil)) { XCTAssertTrue($0 is DeviceRouter.NotFound) }
    }

    func testToolList() {
        let tools = FleetTools.nativeTools
        let names = tools.map(\.name)
        XCTAssertEqual(Set(names).count, names.count, "tool names are unique")
        for n in ["list_devices", "device_details", "devicectl", "devicectl_help", "coredevice_action", "coredevice_feature",
                  "remote", "hid_button", "quicktime_capture", "developer_disk_image", "carplay", "record_screen", "pair_device", "sidecar", "camera", "crown", "remote_mac",
                  "screenshot", "tap", "swipe", "type_text", "press_button", "open_app", "open_url", "clipboard",
                  "ui_tree", "read_screen", "phone_setup", "self_check", "control_status"] {
            XCTAssertTrue(names.contains(n), "missing \(n)")
        }
        XCTAssertFalse(names.contains { $0.hasPrefix("iphone_") })
        for t in tools where !["list_devices", "devicectl_help", "remote_mac"].contains(t.name) {
            XCTAssertNotNil(t.inputSchema["properties"]?["device"], "\(t.name) takes device")
            XCTAssertEqual(t.inputSchema["type"], "object")
        }
    }

    func testDevicectlToolAddsDevice() async throws {
        let fake = FakeDevicectl()
        let fleet = FleetTools(config: ServerConfig(), devicectl: Devicectl(runner: fake))
        let r = await fleet.call(name: "devicectl", arguments: ["args": ["device", "info", "processes"], "device": "living"])
        XCTAssertFalse(r.isError, "\(r)")
        let call = try XCTUnwrap(fake.calls.last)
        XCTAssertEqual(Array(call.prefix(6)), ["devicectl", "device", "info", "processes", "--device", "TV-1"])
        XCTAssertTrue(call.contains("--json-output"))

        _ = await fleet.call(name: "devicectl", arguments: ["args": ["device", "process", "launch", "--terminate-existing", "com.apple.TVSettings"], "device": "TV-1"])
        XCTAssertEqual(Array(fake.calls.last!.prefix(6)), ["devicectl", "device", "process", "launch", "--device", "TV-1"])

        _ = await fleet.call(name: "devicectl", arguments: ["args": ["list", "devices"]])
        XCTAssertFalse(fake.calls.last!.contains("--device"))
        XCTAssertTrue(FleetTools.needsDevice(["manage", "pair"]))
        XCTAssertFalse(FleetTools.needsDevice(["manage", "ddis", "update"]))
    }

    func testTouchToolsExplainOtherPlatforms() async {
        let fleet = FleetTools(config: ServerConfig(), devicectl: Devicectl(runner: FakeDevicectl()))
        let r = await fleet.call(name: "swipe", arguments: ["device": "Pedro's Watch", "from_x": 1, "from_y": 1, "to_x": 2, "to_y": 2])
        XCTAssertTrue(r.isError)
        guard case .text(let t) = r.content.first else { return XCTFail() }
        XCTAssertTrue(t.contains("touch screen") && t.contains("watchOS"), t)
    }

    func testRouteReportAndList() async throws {
        let fleet = FleetTools(config: ServerConfig(), devicectl: Devicectl(runner: FakeDevicectl()))
        let r = await fleet.call(name: "list_devices", arguments: ["include_capture": false])
        XCTAssertFalse(r.isError)
        guard case .text(let t) = r.content.first else { return XCTFail() }
        let j = try JSONValue.parse(t)
        XCTAssertEqual(j["devices"]?.arrayValue?.count, 5)
        XCTAssertEqual(j["devices"]?[2]?["platform"], "tvOS")
        let report = try fleet.routeReport(try devices()[2])
        XCTAssertNotNil(report["routes"]?["remoteProtocol"])
        XCTAssertNotNil(report["routes"]?["webDriverAgent"])
        XCTAssertNil(try fleet.routeReport(try devices()[3])["routes"]?["webDriverAgent"])
    }

    func testXPCJSONRoundTrip() {
        let v: JSONValue = ["a": 1, "b": "text", "c": true, "d": ["$uint64": 7], "e": ["$data": "AQID"],
                            "f": ["$uuid": "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"], "g": [1.5, "x"]]
        let back = XPCJSON.json(from: XPCJSON.xpc(from: v))
        XCTAssertEqual(back, v)
    }

    func testCarPlayDisplayPicking() {
        let main: JSONValue = ["identifier": "1", "isMain": true]
        let car: JSONValue = ["identifier": "CAR-7", "name": "CarPlay"]
        XCTAssertTrue(FleetTools.isMainDisplay(main))
        XCTAssertFalse(FleetTools.isMainDisplay(car))
        XCTAssertEqual(FleetTools.displayID(car), "CAR-7")
        XCTAssertEqual(FleetTools.displayID(["uniqueID": "U-1", "name": "CarPlay"]), "U-1")
    }

    /// A tiny MCP server in Python stands in for the Apple TV helper.
    func testChildMCPProxy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("child-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("fake-helper")
        try """
        #!/usr/bin/env python3
        import json, sys
        for line in sys.stdin:
            m = json.loads(line)
            if "id" not in m: continue
            meth = m["method"]
            if meth == "initialize": r = {"protocolVersion": "2025-06-18", "capabilities": {}, "serverInfo": {"name": "appletv", "version": "1"}}
            elif meth == "tools/list": r = {"tools": [{"name": "press", "description": "Press a button", "inputSchema": {"type": "object", "properties": {"button": {"type": "string"}}}}]}
            elif meth == "tools/call": r = {"content": [{"type": "text", "text": "pressed " + m["params"]["arguments"].get("button", "?")}], "isError": False}
            else: r = {}
            sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}) + "\\n"); sys.stdout.flush()
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let child = ChildMCP(executable: script.path, prefix: "appletv_")
        defer { child.stop() }
        let fleet = FleetTools(config: ServerConfig(), devicectl: Devicectl(runner: FakeDevicectl()), appleTV: child)
        XCTAssertTrue(fleet.tools.contains { $0.name == "appletv_press" })
        let r = await fleet.call(name: "appletv_press", arguments: ["button": "menu"])
        XCTAssertEqual(r.content, [.text("pressed menu")])
        // A device Xcode doesn't know falls back to the Remote protocol for an Apple TV job.
        let fb = await fleet.call(name: "press_button", arguments: ["button": "select", "device": "Bedroom TV"])
        XCTAssertEqual(fb.content, [.text("pressed select")])

        let missing = ChildMCP(executable: dir.appendingPathComponent("nope").path, prefix: "appletv_")
        XCTAssertEqual(missing.tools().count, 0)
        XCTAssertNotNil(missing.lastError)
    }

    func testSimulatorsAreDevices() throws {
        let json = try JSONValue.parse("""
        {"devices":{
          "com.apple.CoreSimulator.SimRuntime.iOS-27-1":[{"udid":"SIM-PHONE","name":"iPhone 17 Pro","state":"Booted","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"},
                                                         {"udid":"SIM-PAD","name":"iPad Pro 13-inch (M5)","state":"Booted","deviceTypeIdentifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5"}],
          "com.apple.CoreSimulator.SimRuntime.tvOS-27-0":[{"udid":"SIM-TV","name":"Apple TV 4K (3rd generation)","state":"Booted"}],
          "com.apple.CoreSimulator.SimRuntime.watchOS-27-0":[{"udid":"SIM-WATCH","name":"Apple Watch Series 11 (46mm)","state":"Booted"}],
          "com.apple.CoreSimulator.SimRuntime.xrOS-27-0":[{"udid":"SIM-VISION","name":"Apple Vision Pro","state":"Booted"}],
          "com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"OFF","name":"iPhone 16","state":"Shutdown"}]
        }}
        """)
        let sims = Simctl.devices(from: json)
        XCTAssertEqual(sims.count, 5)
        let byID = Dictionary(uniqueKeysWithValues: sims.map { ($0.identifier, $0) })
        XCTAssertEqual(byID["SIM-PHONE"]?.devicePlatform, .iOS)
        XCTAssertEqual(byID["SIM-PAD"]?.devicePlatform, .iPadOS)
        XCTAssertEqual(byID["SIM-TV"]?.devicePlatform, .tvOS)
        XCTAssertEqual(byID["SIM-WATCH"]?.devicePlatform, .watchOS)
        XCTAssertEqual(byID["SIM-VISION"]?.devicePlatform, .visionOS)
        XCTAssertEqual(byID["SIM-PHONE"]?.osVersion, "27.1")
        XCTAssertTrue(sims.allSatisfy(\.isSimulator))
        XCTAssertEqual(try DeviceRouter.pick(sims, query: "watch").identifier, "SIM-WATCH")

        let apps = Simctl.apps(from: ["com.apple.Preferences": ["CFBundleDisplayName": "Settings", "ApplicationType": "System"],
                                      "com.example.app": ["CFBundleName": "Example", "ApplicationType": "User"]])
        XCTAssertEqual(apps.map(\.name), ["Example", "Settings"])
        XCTAssertEqual(DevicectlParser.findApp(apps, query: "settings")?.bundleIdentifier, "com.apple.Preferences")
    }

    /// Booted simulators join the device list beside real devices, and tools route to simctl.
    func testSimulatorRouting() async throws {
        final class Runner: CommandRunner, @unchecked Sendable {
            var calls: [[String]] = []
            func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String) {
                calls.append(arguments)
                if arguments.starts(with: ["simctl", "list", "devices", "booted", "-j"]) {
                    return (0, #"{"devices":{"com.apple.CoreSimulator.SimRuntime.tvOS-27-0":[{"udid":"SIM-TV","name":"Apple TV","state":"Booted"}]}}"#, "")
                }
                if let i = arguments.firstIndex(of: "--json-output") {
                    try #"{"result":{"devices":[]}}"#.write(toFile: arguments[i + 1], atomically: true, encoding: .utf8)
                }
                return (0, "copied", "")
            }
        }
        let r = Runner()
        let fleet = FleetTools(config: ServerConfig(), devicectl: Devicectl(runner: r), simctl: Simctl(runner: r))
        let devices = try fleet.router.devices()
        XCTAssertEqual(devices.map(\.identifier), ["SIM-TV"])
        let url = await fleet.call(name: "open_url", arguments: ["url": "https://example.com"])
        XCTAssertFalse(url.isError, "\(url)")
        XCTAssertTrue(r.calls.contains(["simctl", "openurl", "SIM-TV", "https://example.com"]))
        let clip = await fleet.call(name: "clipboard", arguments: [:])
        XCTAssertFalse(clip.isError)
        XCTAssertTrue(r.calls.contains(["simctl", "pbpaste", "SIM-TV"]))
        let swipe = await fleet.call(name: "swipe", arguments: ["from_x": 1, "from_y": 1, "to_x": 2, "to_y": 2])
        XCTAssertTrue(swipe.isError)
    }

    /// Xcode 27's devicectl lists simulators beside real devices ("sameMachine"). They are
    /// marked as simulators, a booted one is reached through simctl, and with no device named a
    /// real device is picked.
    func testAllowedDevices() {
        XCTAssertNil(DeviceRouter.allowedFromEnvironment([:]))
        XCTAssertEqual(DeviceRouter.allowedFromEnvironment(["APPLE_DEVICE_MCP_ALLOWED_DEVICES": " Pedro's iPhone , TV-1 ,"]), ["Pedro's iPhone", "TV-1"])
        let r = DeviceRouter(devicectl: Devicectl(), allowed: ["tv-1"])
        XCTAssertTrue(r.isAllowed(DeviceInfo(identifier: "TV-1", name: "Living Room")))
        XCTAssertFalse(r.isAllowed(DeviceInfo(identifier: "PHONE", name: "iPhone")))
        XCTAssertTrue(DeviceRouter(devicectl: Devicectl(), allowed: nil).isAllowed(DeviceInfo(identifier: "X", name: "Y")))
    }

    func testWatchTouchNeedsDigitizer() {
        var w = DeviceInfo(identifier: "W", name: "Watch", platform: "watchOS", deviceType: "appleWatch")
        XCTAssertFalse(FleetTools.watchTakesTouch(w))
        w.capabilities = ["com.apple.coredevice.feature.remote.hid.digitizer"]
        XCTAssertTrue(FleetTools.watchTakesTouch(w))
        let phone = DeviceInfo(identifier: "P", name: "Phone", platform: "iOS", deviceType: "iPhone", capabilities: w.capabilities)
        XCTAssertFalse(FleetTools.watchTakesTouch(phone))
    }

    func testToolNamesInMessages() {
        let r = FleetTools.withToolNames(.text("Use iphone_read_screen and iphone_tap_text, or iphone_status. Type with iphone_type_text."))
        XCTAssertEqual(r.textContent, "Use read_screen and tap_text, or control_status. Type with type_text.")
    }

    func testCarPlayDisplayChoice() throws {
        let lcd = try JSONValue.parse(Data(#"{"name":"LCD","uniqueID":"LCD"}"#.utf8))
        let car = try JSONValue.parse(Data(#"{"name":"CarPlay","uniqueID":"car-1"}"#.utf8))
        XCTAssertNil(FleetTools.carPlayDisplay([lcd]))
        XCTAssertTrue(FleetTools.isMainDisplay(lcd))
        XCTAssertEqual(FleetTools.carPlayDisplay([lcd, car]), "car-1")
    }

    func testOutputCapAndFeatureFallback() {
        let long = String(repeating: "a", count: 50_000)
        let cut = FleetTools.capped(long, hint: "Narrow it.")
        XCTAssertTrue(cut.count < 41_000)
        XCTAssertTrue(cut.contains("cut at 40000 of 50000 characters. Narrow it."))
        XCTAssertEqual(FleetTools.capped("short", hint: "x"), "short")
        XCTAssertEqual(FleetTools.devicectlForFeature("com.apple.coredevice.feature.getlockstate")?.1, "lockState")
        XCTAssertNil(FleetTools.devicectlForFeature("com.apple.coredevice.feature.somethingelse"))
    }

    func testLockStateParsing() {
        XCTAssertEqual(DevicectlParser.lockState(["passcodeRequired": true]), true)
        XCTAssertEqual(DevicectlParser.lockState(["isUnlocked": true]), false)
        XCTAssertNil(DevicectlParser.lockState(["other": 1]))
    }

    func testDevicectlListsSimulators() async throws {
        final class Runner: CommandRunner, @unchecked Sendable {
            var calls: [[String]] = []
            func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String) {
                calls.append(arguments)
                if arguments.starts(with: ["simctl", "list", "devices", "booted", "-j"]) {
                    return (0, #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-2":[{"udid":"SIM-18","name":"iPhone 18 Pro","state":"Booted"}]}}"#, "")
                }
                if let i = arguments.firstIndex(of: "--json-output") {
                    let json = #"""
                    {"result":{"devices":[
                     {"identifier":"PHONE","deviceProperties":{"name":"Pedro's iPhone","osVersionNumber":"27.2.1"},
                      "hardwareProperties":{"udid":"00008120-X","platform":"iOS","deviceType":"iPhone","reality":"physical"},
                      "connectionProperties":{"tunnelState":"connected","transportType":"localNetwork","pairingState":"paired"}},
                     {"identifier":"SIM-17","deviceProperties":{"name":"iPhone 17","osVersionNumber":"27.2"},
                      "hardwareProperties":{"udid":"SIM-17","platform":"iOS","deviceType":"iPhone","reality":"virtual"},
                      "connectionProperties":{"tunnelState":"disconnected","transportType":"sameMachine","pairingState":"paired"}},
                     {"identifier":"SIM-18","deviceProperties":{"name":"iPhone 18 Pro","osVersionNumber":"27.2"},
                      "hardwareProperties":{"udid":"SIM-18","platform":"iOS","deviceType":"iPhone"},
                      "connectionProperties":{"tunnelState":"disconnected","transportType":"sameMachine","pairingState":"paired"}}]}}
                    """#
                    try json.write(toFile: arguments[i + 1], atomically: true, encoding: .utf8)
                }
                return (0, "", "")
            }
        }
        let r = Runner()
        let fleet = FleetTools(config: ServerConfig(), devicectl: Devicectl(runner: r), simctl: Simctl(runner: r))
        let devices = try fleet.router.devices()
        XCTAssertEqual(devices.map(\.identifier), ["PHONE", "SIM-18", "SIM-17"])
        XCTAssertEqual(devices.map(\.isSimulator), [false, true, true])
        XCTAssertEqual(devices.map(\.isConnected), [true, true, false])
        XCTAssertEqual(try DeviceRouter.pick(devices, query: nil).identifier, "PHONE")
        let booted = await fleet.call(name: "open_url", arguments: ["device": "iPhone 18 Pro", "url": "https://example.com"])
        XCTAssertFalse(booted.isError, "\(booted)")
        XCTAssertTrue(r.calls.contains(["simctl", "openurl", "SIM-18", "https://example.com"]))
        let stopped = await fleet.call(name: "open_url", arguments: ["device": "iPhone 17", "url": "https://example.com"])
        XCTAssertTrue(stopped.isError)
        XCTAssertTrue("\(stopped)".contains("simulator that isn"), "\(stopped)")
    }

    /// A foldable simulator (two screens) makes simctl ask which display; the primary one is used.
    func testSimulatorPrimaryDisplay() {
        let msg = """
            simctl io X failed: An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=22):
            Cannot choose between 2 displays. Specify one with --display:
                --display=3  LCD-1 (primary-1) 2007x2853
                --display=1  LCD (primary) 1398x2034
            Invalid argument
            """
        XCTAssertEqual(Simctl.primaryDisplayOption(msg), "--display=1")
        XCTAssertNil(Simctl.primaryDisplayOption("simctl io X failed: code=60"))
    }

    func testLockIsJudgedFromTheScreen() {
        let home = Thumbnail(pixels: [UInt8](repeating: 180, count: 100))
        let lockScreen = Thumbnail(pixels: [UInt8](repeating: 60, count: 100))
        let dark = Thumbnail(pixels: [UInt8](repeating: 2, count: 100))
        typealias D = CoreDeviceDriver
        XCTAssertEqual(D.judgeLock(reported: true, before: home, after: home),
                       .unsure("devicectl reports it locked, but its screen still shows the same picture"))
        XCTAssertEqual(D.judgeLock(reported: false, before: home, after: home), .unchanged)
        XCTAssertEqual(D.judgeLock(reported: nil, before: home, after: home), .unchanged)
        if case .locked = D.judgeLock(reported: true, before: home, after: lockScreen) {} else { XCTFail("changed and locked") }
        if case .locked = D.judgeLock(reported: nil, before: home, after: dark) {} else { XCTFail("dark") }
        if case .unsure = D.judgeLock(reported: false, before: home, after: lockScreen) {} else { XCTFail("changed but unlocked") }
    }

    func testLongListsAreCutNotDoubled() {
        let apps: [JSONValue] = (0..<3000).map { .object(["bundleIdentifier": .string("com.example.app\($0)"), "name": .string("App \($0)")]) }
        let j: JSONValue = ["result": ["apps": .array(apps)]]
        let (kept, note) = FleetTools.shortened(j, limit: 40_000)
        XCTAssertLessThanOrEqual(kept.jsonString().count, 40_000)
        XCTAssertGreaterThan(kept["result"]?["apps"]?.arrayValue?.count ?? 0, 0)
        XCTAssertTrue(note?.contains("result.apps: first") == true, note ?? "")
        XCTAssertTrue(note?.contains("of 3000") == true, note ?? "")
        let small: JSONValue = ["a": 1]
        XCTAssertNil(FleetTools.shortened(small, limit: 100).1)
    }

    func testHelpSubcommandsSkipDescriptionLines() {
        let help = """
            OVERVIEW: Get information about a device.

            SUBCOMMANDS:
              apps                    Lists apps installed
                                      on the device.
              details                 Details about the device.
              lockState               Whether the device is locked.

              See 'devicectl help <subcommand>' for detailed help.
            """
        XCTAssertEqual(FleetTools.parseSubcommands(help), ["apps", "details", "lockState"])
    }

    private func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var it = s.makeIterator()
        while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
        return out
    }

    func testScreenSharingKeyExchange() {
        let prime = BigUInt(bytes: hex("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF"))
        let e = BigUInt(bytes: hex("a139263059f28c105d1fb17c2390c192cfd3ac94af0f21ddb66cad4a268d116ece1738f7d93d9c172411e20b8f6b0d549b6f03675a1600a35a099950d836f675cc81e74ef5e8e25d940ed904759531985d5d9dc9f81818e811892f902bd23f0824128b2f330c5c7fd0a6a3a4506513270e269e0d37f2a74de452e6b438"))
        XCTAssertEqual(BigUInt(2).power(e, modulus: prime).bytes(length: 128),
                       hex("d13ad6df94761ba30a08e04b72c0a0d81c2259cf3ee64acae290c023bc2d5f981d9fab7ebcab03f986c84dacdb98a226cc64b35f0d0dbaf4b3ee41ab0e9c4fdc8366dd14836db7b67959508c765300ac463e5a8e96f90578717b472f92d7107ff7f494acbcad2099492edb7630306ad9f79ab492adc8a854f3c738ed7f2f64d9"))
        XCTAssertEqual(try RFBClient.aes128ECB(hex("00112233445566778899aabbccddeeff"), key: hex("000102030405060708090a0b0c0d0e0f")),
                       hex("69c4e0d86a7b0430d8cdb78070b4c55a"))
    }

    func testScreenSharingKeysAndHosts() {
        XCTAssertEqual(Keysym.parse("return"), 0xFF0D)
        XCTAssertEqual(Keysym.parse("Command"), 0xFFEB)
        XCTAssertEqual(Keysym.parse("a"), 0x61)
        XCTAssertEqual(Keysym.forCharacter("é"), [0xE9])
        XCTAssertEqual(Keysym.forCharacter("€"), [0x0100_20AC])
        XCTAssertNil(Keysym.parse("nonsense"))
        XCTAssertTrue(RemoteMacs.split("studio.local") == ("studio.local", 5900))
        XCTAssertTrue(RemoteMacs.split("10.0.0.2:5901") == ("10.0.0.2", 5901))
        XCTAssertTrue(RemoteMacs.split("[fe80::1]:5902") == ("fe80::1", 5902))
        XCTAssertTrue(RemoteMacs.split("fe80::1") == ("fe80::1", 5900))
    }
}
