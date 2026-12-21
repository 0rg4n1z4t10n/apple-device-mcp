import XCTest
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

    func testANSI() {
        XCTAssertTrue(ANSIKeyMap.lookup("a")! == (0, false))
        XCTAssertTrue(ANSIKeyMap.lookup("A")! == (0, true))
        XCTAssertTrue(ANSIKeyMap.lookup("@")! == (19, true))
        XCTAssertNil(ANSIKeyMap.lookup("é"))
    }

    func testLiveLayoutCoversASCII() {
        let map = KeyboardLayout.currentMap()
        for c in "abcxyz0123456789 ABC.,-" {
            XCTAssertNotNil(map[c], "no key for \(c)")
        }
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
    }

    func testReadingOrder() {
        let sorted = TextRecognizer.sortReadingOrder([item("b", 100, 0), item("c", 0, 100), item("a", 0, 2)])
        XCTAssertEqual(sorted.map(\.text), ["a", "b", "c"])
    }
}

final class ConfigTests: XCTestCase {
    func testEnvironment() {
        let c = ServerConfig.fromEnvironment([
            "IPHONE_MCP_BACKEND": "WDA", "IPHONE_MCP_WDA_URL": "http://10.0.0.2:8100",
            "IPHONE_MCP_SCALE": "1", "IPHONE_MCP_DRAG_MODE": "mouse", "IPHONE_MCP_INVERT_SCROLL": "yes",
        ])
        XCTAssertEqual(c.backend, .wda)
        XCTAssertEqual(c.wdaURL?.absoluteString, "http://10.0.0.2:8100/")
        XCTAssertEqual(c.defaultScale, 1)
        XCTAssertEqual(c.dragMode, .mouse)
        XCTAssertTrue(c.invertScroll)
        XCTAssertEqual(ServerConfig.fromEnvironment([:]).backend, .auto)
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
