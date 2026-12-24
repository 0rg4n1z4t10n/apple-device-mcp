import XCTest
import XPC
@testable import IPhoneKit
@testable import MCPKit

final class GeometryTests: XCTestCase {
    func testMapProportional() throws {
        let p = try CoordinateMapper.map(Point(x: 300, y: 600), from: Size(width: 600, height: 1200),
                                         into: Box(x: 100, y: 50, width: 300, height: 650))
        XCTAssertEqual(p.x, 250, accuracy: 0.001)
        XCTAssertEqual(p.y, 375, accuracy: 0.001)
    }

    func testMapRejectsOutside() {
        XCTAssertThrowsError(try CoordinateMapper.map(Point(x: 700, y: 10), from: Size(width: 600, height: 1200),
                                                      into: Box(x: 0, y: 0, width: 1, height: 1)))
        XCTAssertThrowsError(try CoordinateMapper.map(Point(x: 1, y: 1), from: Size(width: 0, height: 0),
                                                      into: Box(x: 0, y: 0, width: 1, height: 1)))
    }

    func testMapClampsWithinTolerance() throws {
        let p = try CoordinateMapper.map(Point(x: 601, y: -1), from: Size(width: 600, height: 1200),
                                         into: Box(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(p, Point(x: 1, y: 0))
    }

    func testPath() {
        let path = CoordinateMapper.path(from: Point(x: 0, y: 0), to: Point(x: 10, y: 20), steps: 4)
        XCTAssertEqual(path.count, 5)
        XCTAssertEqual(path.last, Point(x: 10, y: 20))
        XCTAssertEqual(path[2], Point(x: 5, y: 10))
    }

    func testScrollDownMovesFingerUp() {
        let (a, b) = ScrollDirection.down.drag(center: Point(x: 100, y: 500), distance: 400)
        XCTAssertEqual(a, Point(x: 100, y: 700))
        XCTAssertEqual(b, Point(x: 100, y: 300))
        let (c, d) = ScrollDirection.right.drag(center: Point(x: 100, y: 500), distance: 100)
        XCTAssertGreaterThan(c.x, d.x)
    }

    func testOutputSize() {
        XCTAssertTrue(ImageSizing.outputSize(points: Size(width: 300, height: 650), scale: 2, maxDimension: 1568) == (600, 1300))
        XCTAssertTrue(ImageSizing.outputSize(points: Size(width: 400, height: 900), scale: 2, maxDimension: 900) == (400, 900))
        XCTAssertTrue(ImageSizing.outputSize(points: Size(width: 400, height: 900), scale: 3, maxDimension: 0) == (1200, 2700))
    }
}

final class DevicectlTests: XCTestCase {
    static let devicesJSON = """
    {"info":{"outcome":"success"},"result":{"devices":[
      {"identifier":"AAAA-1111","deviceProperties":{"name":"Test iPhone","osVersionNumber":"27.2"},
       "hardwareProperties":{"udid":"00008110-XYZ","platform":"iOS","deviceType":"iPhone","marketingName":"iPhone 16 Pro","productType":"iPhone17,1"},
       "connectionProperties":{"tunnelState":"connected","transportType":"wired","pairingState":"paired","tunnelIPAddress":"fd12:3456::1"}},
      {"identifier":"BBBB-2222","deviceProperties":{"name":"Living Room"},
       "hardwareProperties":{"platform":"tvOS","deviceType":"appleTV"},
       "connectionProperties":{"tunnelState":"disconnected"}}
    ]}}
    """

    static let appsJSON = """
    {"result":{"apps":[
      {"bundleIdentifier":"com.apple.Preferences","name":"Settings","version":"27.2","removable":false},
      {"bundleIdentifier":"com.facebook.WebDriverAgentRunner.xctrunner","name":"WebDriverAgentRunner-Runner","version":"1.0"},
      {"bundleIdentifier":"com.apple.mobilesafari","name":"Safari"}
    ]}}
    """

    func testParseDevices() throws {
        let devices = try DevicectlParser.devices(from: Data(Self.devicesJSON.utf8))
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices[0].name, "Test iPhone")
        XCTAssertEqual(devices[0].udid, "00008110-XYZ")
        XCTAssertEqual(devices[0].tunnelIPAddress, "fd12:3456::1")
        XCTAssertTrue(devices[0].isPhoneOrPad)
        XCTAssertFalse(devices[1].isPhoneOrPad)
    }

    func testSelect() throws {
        let devices = try DevicectlParser.devices(from: Data(Self.devicesJSON.utf8))
        XCTAssertEqual(try DevicectlParser.select(devices, query: nil).identifier, "AAAA-1111")
        XCTAssertEqual(try DevicectlParser.select(devices, query: "living").identifier, "BBBB-2222")
        XCTAssertEqual(try DevicectlParser.select(devices, query: "00008110-XYZ").identifier, "AAAA-1111")
        XCTAssertThrowsError(try DevicectlParser.select(devices, query: "kitchen"))
        XCTAssertThrowsError(try DevicectlParser.select([], query: nil))
    }

    func testParseAndFindApps() throws {
        let apps = try DevicectlParser.apps(from: Data(Self.appsJSON.utf8))
        XCTAssertEqual(apps.map(\.name), ["Safari", "Settings", "WebDriverAgentRunner-Runner"])
        XCTAssertEqual(DevicectlParser.findApp(apps, query: "settings")?.bundleIdentifier, "com.apple.Preferences")
        XCTAssertEqual(DevicectlParser.findApp(apps, query: "com.apple.mobilesafari")?.name, "Safari")
        XCTAssertEqual(WDALocator.findRunner(in: apps, preferred: nil)?.bundleIdentifier, "com.facebook.WebDriverAgentRunner.xctrunner")
    }

    func testDevicectlUsesJSONOutputFile() throws {
        final class FakeRunner: CommandRunner {
            var lastArgs: [String] = []
            func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String) {
                lastArgs = arguments
                let i = arguments.firstIndex(of: "--json-output")!
                try DevicectlTests.devicesJSON.write(toFile: arguments[i + 1], atomically: true, encoding: .utf8)
                return (0, "", "")
            }
        }
        let runner = FakeRunner()
        let devices = try Devicectl(runner: runner).listDevices()
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(Array(runner.lastArgs.prefix(3)), ["devicectl", "list", "devices"])
    }

    func testOpenURLAndClipboardCommands() throws {
        final class Recorder: CommandRunner {
            var calls: [[String]] = []
            func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> (status: Int32, stdout: String, stderr: String) {
                calls.append(arguments)
                return (0, "copied text", "")
            }
        }
        let r = Recorder()
        let d = Devicectl(runner: r)
        let device = DeviceInfo(identifier: "UUID-1", name: "Test iPhone")
        try d.openURL("myapp://path", device: device)
        XCTAssertEqual(Array(r.calls[0].prefix(4)), ["devicectl", "device", "process", "openURL"])
        XCTAssertTrue(r.calls[0].contains("myapp://path") && r.calls[0].contains("UUID-1"))
        XCTAssertEqual(try d.pasteboardText(device: device), "copied text")
        XCTAssertEqual(Array(r.calls[1].prefix(4)), ["devicectl", "device", "pasteboard", "paste"])
    }

    func testWDAURL() {
        XCTAssertEqual(WDALocator.url(host: "fd12:3456::1", port: 8100)?.absoluteString, "http://[fd12:3456::1]:8100/")
        XCTAssertEqual(WDALocator.url(host: "127.0.0.1", port: 8100)?.absoluteString, "http://127.0.0.1:8100/")
    }
}

final class KeyTests: XCTestCase {
    func testNamedKeys() {
        XCTAssertEqual(NamedKey.parse("Return"), .return)
        XCTAssertEqual(NamedKey.parse("backspace"), .delete)
        XCTAssertEqual(NamedKey.parse("page-down"), .pageDown)
        XCTAssertEqual(NamedKey.parse("ArrowLeft"), nil)
        XCTAssertEqual(NamedKey.parse("arrow_left"), .left)
        XCTAssertEqual(NamedKey.return.keyCode, 36)
    }

    func testModifiers() throws {
        XCTAssertEqual(try Modifiers.parse(["cmd", "Shift"]), [.command, .shift])
        XCTAssertThrowsError(try Modifiers.parse(["hyper"]))
        XCTAssertEqual(try Args(["modifiers": "cmd+shift"]).strings("modifiers"), ["cmd", "shift"])
    }

    func testTypingPlan() {
        XCTAssertEqual(TypingPlan.plan("hi\nthere"), [.text("hi"), .key(.return), .text("there")])
        XCTAssertEqual(TypingPlan.plan("a\tb\n"), [.text("a"), .key(.tab), .text("b"), .key(.return)])
    }

}

final class WDARequestTests: XCTestCase {
    func testTapShape() {
        let r = WDARequests.tap(Point(x: 10.4, y: 20.6), count: 2)
        let finger = r["actions"]?.arrayValue?.first
        XCTAssertEqual(finger?["parameters"]?["pointerType"], "touch")
        let actions = finger?["actions"]?.arrayValue ?? []
        XCTAssertEqual(actions.first?["x"], .double(10))
        XCTAssertEqual(actions.first?["y"], .double(21))
        XCTAssertEqual(actions.filter { $0["type"] == "pointerDown" }.count, 2)
    }

    func testDragAndKeys() {
        let r = WDARequests.drag(from: Point(x: 0, y: 0), to: Point(x: 5, y: 5), duration: 0.3, hold: 0)
        let moves = r["actions"]?.arrayValue?.first?["actions"]?.arrayValue?.filter { $0["type"] == "pointerMove" } ?? []
        XCTAssertEqual(moves.last?["duration"], .int(300))
        XCTAssertEqual(WDARequests.keys("ab")["value"], ["a", "b"])
    }
}

final class TextMatchTests: XCTestCase {
    func item(_ t: String, _ x: Double, _ y: Double) -> TextItem {
        TextItem(text: t, confidence: 1, box: Box(x: x, y: y, width: 50, height: 20))
    }

    func testMatchTiers() {
        let items = [item("General settings", 0, 0), item("General", 0, 100), item("Généralement", 0, 200)]
        XCTAssertEqual(TextRecognizer.match("general", in: items)?.box.y, 100)
        XCTAssertEqual(TextRecognizer.match("settings", in: items)?.box.y, 0)
        XCTAssertEqual(TextRecognizer.match("generalement", in: items)?.box.y, 200)
        XCTAssertNil(TextRecognizer.match("wifi", in: items))
        XCTAssertEqual(TextRecognizer.match("wi-fi", in: [item("Wi\u{2010}Fi", 0, 7)])?.box.y, 7)
    }

    func testReadingOrder() {
        let sorted = TextRecognizer.sortReadingOrder([item("b", 100, 0), item("c", 0, 100), item("a", 0, 2)])
        XCTAssertEqual(sorted.map(\.text), ["a", "b", "c"])
    }
}

final class ConfigTests: XCTestCase {
    func testEnvironment() {
        let c = ServerConfig.fromEnvironment([
            "IPHONE_MCP_WDA_URL": "http://10.0.0.2:8100", "IPHONE_MCP_SCALE": "1",
            "IPHONE_MCP_DEVICE": "Test iPhone", "IPHONE_MCP_WDA_BUNDLE_ID": "com.example.WebDriverAgentRunner.xctrunner",
        ])
        XCTAssertEqual(c.wdaURL?.absoluteString, "http://10.0.0.2:8100/")
        XCTAssertEqual(c.defaultScale, 1)
        XCTAssertEqual(c.defaultDevice, "Test iPhone")
        XCTAssertEqual(c.wdaBundleId, "com.example.WebDriverAgentRunner.xctrunner")
        XCTAssertNil(ServerConfig.fromEnvironment([:]).wdaURL)
        XCTAssertNil(ServerConfig.parseURL("localhost:8100"))
    }

    func testToolDefinitionsAreWellFormed() {
        let names = IPhoneTools.all.map(\.name)
        XCTAssertEqual(Set(names).count, names.count)
        for t in IPhoneTools.all {
            XCTAssertTrue(t.name.hasPrefix("iphone_"))
            XCTAssertEqual(t.inputSchema["type"], "object")
            for r in t.inputSchema["required"]?.arrayValue ?? [] {
                XCTAssertNotNil(t.inputSchema["properties"]?[r.stringValue!], "\(t.name) requires undeclared \(r)")
            }
        }
    }
}

final class NativeUITests: XCTestCase {
    static let source = """
    {"type":"XCUIElementTypeApplication","name":"Settings","label":"Settings","rect":{"x":0,"y":0,"width":393,"height":852},"children":[
      {"type":"XCUIElementTypeWindow","rect":{"x":0,"y":0,"width":393,"height":852},"children":[
        {"type":"XCUIElementTypeOther","rect":{"x":0,"y":0,"width":393,"height":852},"children":[
          {"type":"XCUIElementTypeCell","name":"General","label":"General","rect":{"x":16,"y":300,"width":361,"height":52},"isEnabled":true,"children":[
            {"type":"XCUIElementTypeStaticText","name":"General","label":"General","rect":{"x":60,"y":314,"width":70,"height":22}}
          ]},
          {"type":"XCUIElementTypeSwitch","name":"wifi-switch","label":"Wi-Fi","value":"1","rect":{"x":320,"y":200,"width":51,"height":31}},
          {"type":"XCUIElementTypeButton","name":"offscreen","label":"Hidden","rect":{"x":0,"y":2000,"width":50,"height":50}},
          {"type":"XCUIElementTypeButton","label":"Invisible","isVisible":false,"rect":{"x":0,"y":10,"width":50,"height":50}}
        ]}
      ]}
    ]}
    """

    func elements() throws -> [UIElement] {
        WDASource.flatten(try JSONValue.parse(Self.source), screen: Size(width: 393, height: 852))
    }

    func testFlatten() throws {
        let e = try elements()
        XCTAssertEqual(e.map(\.type), ["Cell", "StaticText", "Switch"])
        XCTAssertEqual(e[2].value, "1")
        let j = e[2].json(scale: 2)
        XCTAssertEqual(j["x"], .int(691))
        XCTAssertEqual(j["id"], "wifi-switch")
        XCTAssertEqual(j["label"], "Wi-Fi")
    }

    func testMatchPrefersInnermostAndHonorsType() throws {
        let e = try elements()
        XCTAssertEqual(WDASource.match("general", in: e)?.type, "StaticText")
        XCTAssertEqual(WDASource.match("general", in: e, type: "cell")?.type, "Cell")
        XCTAssertEqual(WDASource.match("wifi-switch", in: e)?.label, "Wi-Fi")
        XCTAssertNil(WDASource.match("bluetooth", in: e))
    }

    func testHardwareButtons() {
        XCTAssertEqual(HardwareButton.parse("Volume Up"), .volumeUp)
        XCTAssertEqual(HardwareButton.volumeDown.wdaName, "volumeDown")
        XCTAssertNil(HardwareButton.parse("power"))
    }

    func testThumbnailDifference() {
        let a = Thumbnail(pixels: [UInt8](repeating: 0, count: 100))
        var px = [UInt8](repeating: 0, count: 100)
        for i in 0..<5 { px[i] = 255 }
        px[50] = 5 // below the noise floor
        let b = Thumbnail(pixels: px)
        XCTAssertEqual(a.difference(to: b), 0.05, accuracy: 0.0001)
        XCTAssertEqual(a.difference(to: a), 0)
    }
}

final class CoreDeviceWireTests: XCTestCase {
    func testKeyboardReport() {
        let r = CoreDeviceHIDWire.keyboardReport(pressed: [0x04, 0xE1], timestamp: 0x0102_0304_0506)
        XCTAssertEqual(r.count, 39)
        XCTAssertEqual(r[0], 1)
        XCTAssertEqual(r[1], 0x10)            // usage 4: byte 1, bit 4
        XCTAssertEqual(r[1 + 0xE1 / 8], 0x02) // usage 0xE1: byte 29, bit 1
        XCTAssertEqual(Array(r[31..<37]), [0x06, 0x05, 0x04, 0x03, 0x02, 0x01])
        XCTAssertEqual(Array(r[37...]), [0, 0])
        XCTAssertEqual(CoreDeviceHIDWire.keyboardReport(pressed: [], timestamp: 0).filter { $0 != 0 }, [1])
    }

    func testMessages() {
        let tap = CoreDeviceHIDWire.digitizer(x: 1.2, y: 0.25, event: .start)
        XCTAssertEqual(tap["messageType"] as? String, "IndigoDigitizerEvent")
        XCTAssertEqual(tap["featureIdentifier"] as? String, "com.apple.coredevice.feature.remote.hid.digitizer")
        let payload = tap["payload"] as? [String: Any]
        let point = payload?["pointOne"] as? [String: Double]
        XCTAssertEqual(point?["x"], 1)
        XCTAssertEqual(point?["y"], 0.25)
        XCTAssertEqual(payload?["eventType"] as? UInt64, 0)

        let home = CoreDeviceHIDWire.button(.home, state: .down)
        let hp = home["payload"] as? [String: Any]
        XCTAssertEqual(hp?["usagePage"] as? UInt64, 0x0C)
        XCTAssertEqual(hp?["usageCode"] as? UInt64, 0x40)
        XCTAssertEqual(hp?["state"] as? UInt64, 1)

        let send = CoreDeviceHIDWire.uhidSend(report: [1, 2, 3], serviceID: 0x200)
        let sp = (send["payload"] as? [String: Any])?["send"] as? [String: Any]
        XCTAssertEqual(sp?["_0"] as? Data, Data([1, 2, 3]))
        XCTAssertEqual(sp?["_1"] as? UInt64, 0x200)
        XCTAssertEqual(send["messageType"] as? String, "Request")
    }

    func testXPCConversion() {
        let o = XPCBuild.object(CoreDeviceHIDWire.uhidSend(report: [9, 1], serviceID: 0x101))
        XCTAssertTrue(XPCBuild.isDictionary(o))
        let payload = xpc_dictionary_get_dictionary(o, "payload")!
        let send = xpc_dictionary_get_dictionary(payload, "send")!
        XCTAssertEqual(xpc_dictionary_get_uint64(send, "_1"), 0x101)
        var length = 0
        let bytes = xpc_dictionary_get_data(send, "_0", &length)
        XCTAssertEqual(length, 2)
        XCTAssertEqual(bytes?.assumingMemoryBound(to: UInt8.self).pointee, 9)
        XCTAssertEqual(String(cString: xpc_dictionary_get_string(o, "messageType")!), "Request")
        XCTAssertFalse(xpc_dictionary_get_bool(o, "isBarrier"))
    }

    func testKeyboardMapping() {
        XCTAssertTrue(HIDKeyboard.usage(for: "a")! == (0x04, false))
        XCTAssertTrue(HIDKeyboard.usage(for: "Z")! == (0x1D, true))
        XCTAssertTrue(HIDKeyboard.usage(for: "0")! == (0x27, false))
        XCTAssertTrue(HIDKeyboard.usage(for: "?")! == (0x38, true))
        XCTAssertNil(HIDKeyboard.usage(for: "é"))
        XCTAssertEqual(HIDKeyboard.usage(for: NamedKey.return), 0x28)
        XCTAssertEqual(HIDKeyboard.pressSequence(0x04, modifiers: []), [[0x04], []])
        XCTAssertEqual(HIDKeyboard.pressSequence(0x19, modifiers: [0xE3]), [[0xE3], [0xE3, 0x19], [0xE3], []])
        XCTAssertEqual(HIDKeyboard.modifierUsages([.command, .shift]), [0xE1, 0xE3])
    }

    func testProcessLookup() throws {
        let apps = try DevicectlParser.appURLs(from: Data(#"{"result":{"apps":[{"bundleIdentifier":"com.example.A","url":"file:///private/var/containers/Bundle/Application/X/A.app/"}]}}"#.utf8))
        let procs = try DevicectlParser.processes(from: Data(#"{"result":{"runningProcesses":[{"processIdentifier":7,"executable":"file:///var/containers/Bundle/Application/Y/B.app/B"},{"processIdentifier":42,"executable":"file:///private/var/containers/Bundle/Application/X/A.app/A"}]}}"#.utf8))
        XCTAssertEqual(DevicectlParser.pid(of: apps["com.example.A"]!, in: procs), 42)
        XCTAssertNil(DevicectlParser.pid(of: "file:///var/containers/Bundle/Application/Z/C.app/", in: procs))
    }

    func testBackendParsing() {
        XCTAssertEqual(ServerConfig.parseBackend("devicehub"), .coredevice)
        XCTAssertEqual(ServerConfig.parseBackend("WDA"), .wda)
        XCTAssertEqual(ServerConfig.fromEnvironment([:]).backend, .auto)
        XCTAssertNil(ServerConfig.parseBackend("mirroring"))
    }

    func testFrameworkProbeDoesNotCrash() {
        // On Xcode 26 runners this is false; on Xcode 27 it should load.
        print("CoreDevice usable here: \(CoreDeviceDriver.frameworkAvailable)")
    }
}

final class MediaStreamTests: XCTestCase {
    func testTunnelPrefix() {
        XCTAssertEqual(TunnelAddress.prefix(ofDeviceAddress: "fdd2:1234:abcd:9::1"), "fdd2:1234:abcd:9")
        XCTAssertEqual(TunnelAddress.prefix(ofDeviceAddress: "FDD2:1::1%utun4"), "fdd2:1")
        XCTAssertNil(TunnelAddress.prefix(ofDeviceAddress: "192.168.1.2"))
    }

    func testPicksMacEndOfTunnel() {
        let interfaces = [
            TunnelAddress.Interface(name: "en0", address: "fdd2:1234::2"),
            TunnelAddress.Interface(name: "utun3", address: "fe80::1%utun3"),
            TunnelAddress.Interface(name: "utun7", address: "fdd2:1234::1"),
            TunnelAddress.Interface(name: "utun8", address: "FDD2:1234::2%utun8"),
        ]
        let pick = TunnelAddress.pick(deviceAddress: "fdd2:1234::1", from: interfaces)
        XCTAssertEqual(pick, TunnelAddress.Interface(name: "utun8", address: "fdd2:1234::2"))
        XCTAssertNil(TunnelAddress.pick(deviceAddress: "fdd2:9999::1", from: interfaces))
    }

    func testStartInputShape() {
        let id = UUID()
        let input = MediaStreamGate.startInput(receiverIP: "fdd2::2", receiverPort: 50123, senderIP: "fdd2::1",
                                               offer: Data([1, 2, 3]), sessionID: id)
        XCTAssertEqual(input["receiverPort"] as? UInt64, 50123)
        XCTAssertEqual(input["type"] as? String, "video")
        XCTAssertEqual(input["direction"] as? String, "output")
        XCTAssertEqual(input["clientSupportedFeatures"] as? UInt64, 972)
        let options = input["options"] as? [String: Any]
        let session = options?["avcMediaStreamOptionClientSessionID"] as? [String: Any]
        XCTAssertEqual(session?["uuid"] as? UUID, id)
        let x = XPCBuild.object(input)
        XCTAssertEqual(xpc_dictionary_get_uint64(x, "receiverPort"), 50123)
        let opts = xpc_dictionary_get_dictionary(x, "options")!
        let sess = xpc_dictionary_get_dictionary(opts, "avcMediaStreamOptionClientSessionID")!
        let bytes = xpc_dictionary_get_uuid(sess, "uuid")!
        var t = id.uuid
        let expected = withUnsafeBytes(of: &t) { Array($0) }
        XCTAssertEqual(Array(UnsafeBufferPointer(start: bytes, count: 16)), expected)
    }

    func testActionEnvelope() {
        let m = CoreDeviceAction.message(action: MediaStreamGate.stopAction, deviceIdentifier: "D", input: ["stopAll": true])
        let x = XPCBuild.object(m)
        XCTAssertEqual(String(cString: xpc_dictionary_get_string(x, "CoreDevice.actionIdentifier")!), "com.apple.coredevice.action.mediastreamstop")
        XCTAssertTrue(xpc_dictionary_get_bool(xpc_dictionary_get_dictionary(x, "CoreDevice.input")!, "stopAll"))
        XCTAssertEqual(xpc_dictionary_get_int64(x, "CoreDevice.CoreDeviceDDIProtocolVersion"), 1)
    }

    func testRefusalsPointToTheRightRoute() {
        let ios26 = CoreDeviceServiceError(domain: "com.apple.dt.CoreDeviceError", code: 9021, message: "remote control requires iOS 27.0")
        XCTAssertTrue(MediaStreamGate.classify(ios26) is RemoteControlUnavailable)
        let camera = CoreDeviceServiceError(domain: "com.apple.dt.CoreDeviceError", code: 9022, message: "in use")
        XCTAssertFalse(MediaStreamGate.classify(camera) is RemoteControlUnavailable)
        XCTAssertTrue(String(describing: MediaStreamGate.classify(camera)).contains("camera"))
    }

    func testIOSVersionGate() {
        XCTAssertEqual(CoreDeviceDriver.majorVersion("27.0.1"), 27)
        XCTAssertEqual(CoreDeviceDriver.majorVersion("26.3"), 26)
        XCTAssertNil(CoreDeviceDriver.majorVersion(nil))
    }

    func testKeepAliveArguments() {
        let a = TunnelKeepAlive.arguments(device: "ABC", budget: 600)
        XCTAssertEqual(Array(a.prefix(4)), ["devicectl", "device", "notification", "observe"])
        XCTAssertTrue(a.contains("--session-timeout"))
    }

    func testSharingVerdicts() {
        XCTAssertTrue(SelfCheck.sharingVerdict(usbAlone: true, streamOpened: true, usbFramesDuring: 30, usbStillRunning: true, streamPackets: 200).hasPrefix("Yes"))
        XCTAssertTrue(SelfCheck.sharingVerdict(usbAlone: true, streamOpened: true, usbFramesDuring: 0, usbStillRunning: false, streamPackets: 200).hasPrefix("No"))
        XCTAssertTrue(SelfCheck.sharingVerdict(usbAlone: false, streamOpened: true, usbFramesDuring: 0, usbStillRunning: false, streamPackets: 0).hasPrefix("Couldn't"))
        XCTAssertTrue(SelfCheck.sharingVerdict(usbAlone: true, streamOpened: true, usbFramesDuring: 0, usbStillRunning: true, streamPackets: 50).hasPrefix("Probably"))
    }
}

final class SetupTests: XCTestCase {
    func testFindsServicesInDevicectlAnswer() throws {
        let json = try JSONValue.parse(Data(#"{"result":{"services":[{"name":"com.apple.coredevice.hid.indigo"},{"name":"com.apple.dt.testmanagerd.remote.automation"}]}}"#.utf8))
        let s = PhoneSetup.services(in: json)
        XCTAssertEqual(s["Device Hub input (touch, buttons, keyboard)"], true)
        XCTAssertEqual(s["Remote automation (experimental input for iOS 17 to 26)"], true)
        XCTAssertEqual(s["Device Hub live picture"], false)
    }

    func testFindsServicesInFeatures() {
        let s = PhoneSetup.services(in: .null, features: ["com.apple.coredevice.feature.remote.hid.digitizer",
                                                          "com.apple.coredevice.feature.startmediastream",
                                                          "com.apple.coredevice.feature.capturescreenshot"])
        XCTAssertEqual(s["Device Hub input (touch, buttons, keyboard)"], true)
        XCTAssertEqual(s["Device Hub live picture"], true)
        XCTAssertEqual(s["Screenshots through devicectl"], true)
        XCTAssertEqual(s["Clipboard"], false)
    }

    func testLockdownUDIDMatching() {
        XCTAssertEqual(Lockdown.normalize("00008110-001A2B3C4D5E6F"), Lockdown.normalize("00008110001a2b3c4d5e6f"))
    }

    func testIOS26TriesDeviceHub() {
        XCTAssertEqual(CoreDeviceDriver.majorVersion("26.5.2"), 26)
    }

    func testScrollMeterMeasuresShift() {
        let w = ScrollMeter.width, h = 160
        var rng = SystemRandomNumberGenerator()
        let tall = (0..<(h + 80)).map { _ in (0..<w).map { _ in UInt8.random(in: 0...255, using: &rng) } }
        func frame(_ offset: Int) -> ScrollMeter {
            var px: [UInt8] = []
            for y in 0..<h {
                if y < h / 8 || y >= h - h / 8 { px += [UInt8](repeating: 40, count: w) } else { px += tall[y + offset] }
            }
            return ScrollMeter(pixels: px, w: w, h: h)
        }
        let before = frame(10)
        XCTAssertEqual(frame(10).shift(from: before, horizontal: false), 0)
        let down = frame(40).shift(from: before, horizontal: false) ?? -1
        XCTAssertEqual(down * Double(h), 30, accuracy: 0.6)
        let up = frame(0).shift(from: before, horizontal: false) ?? 1
        XCTAssertEqual(up * Double(h), -10, accuracy: 0.6)
        let other = ScrollMeter(pixels: (0..<(w * h)).map { _ in UInt8.random(in: 0...255, using: &rng) }, w: w, h: h)
        XCTAssertNil(other.shift(from: before, horizontal: false))
    }

    func testAlertReadFromScreen() {
        func item(_ t: String, _ y: Double) -> TextItem { TextItem(text: t, confidence: 1, box: Box(x: 100, y: y, width: 100, height: 20)) }
        let items = [item("Settings", 40), item("\u{201C}Maps\u{201D} Would Like to Send You Notifications", 380),
                     item("Notifications may include alerts.", 410), item("Don\u{2019}t Allow", 470), item("Allow", 470), item("Wi-Fi", 700)]
        let found = IPhoneTools.alertOnScreen(items, height: 852)
        XCTAssertEqual(found?.buttons.map(\.text), ["Don\u{2019}t Allow", "Allow"])
        XCTAssertTrue(found?.text.contains("Would Like to Send You Notifications") == true)
        XCTAssertFalse(found?.text.contains("Settings") == true)
        XCTAssertNil(IPhoneTools.alertOnScreen([item("Wi-Fi", 300), item("Bluetooth", 340)], height: 852))
    }

    func testDeveloperModeFromDetails() {
        XCTAssertEqual(DevicectlParser.developerMode(["deviceProperties": ["developerModeStatus": "enabled"]]), true)
        XCTAssertEqual(DevicectlParser.developerMode(["deviceProperties": ["developerModeStatus": "disabled"]]), false)
        XCTAssertNil(DevicectlParser.developerMode(["other": 1]))
    }
}
