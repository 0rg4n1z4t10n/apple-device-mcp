import CoreGraphics
import CoreText
import XCTest
@testable import IPhoneKit
@testable import MCPKit

/// A phone that draws a few labels and records what was done to it.
final class FakePhone: PhoneDriver {
    let name = "fake"
    let size = Size(width: 300, height: 600)
    var labels: [(String, CGPoint)] = [("Settings", CGPoint(x: 40, y: 100)), ("Wi-Fi", CGPoint(x: 40, y: 300))]
    var taps: [Point] = []
    var drags: [(Point, Point)] = []
    var typed: [String] = []
    var keys: [NamedKey] = []
    var homeCount = 0
    var spotlightCount = 0

    func status() async -> [String: JSONValue] { ["backend": "fake"] }

    func capture() async throws -> Capture {
        let scale = 2
        let w = Int(size.width) * scale, h = Int(size.height) * scale
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = CTFontCreateWithName("Helvetica" as CFString, 22 * CGFloat(scale), nil)
        for (text, origin) in labels {
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            // CoreGraphics has a bottom-left origin; labels are given top-left.
            ctx.textPosition = CGPoint(x: origin.x * CGFloat(scale), y: CGFloat(h) - origin.y * CGFloat(scale))
            CTLineDraw(line, ctx)
        }
        return Capture(image: ctx.makeImage()!, size: size)
    }

    func tap(at p: Point, count: Int) async throws { taps.append(p) }
    func longPress(at p: Point, duration: Double) async throws { taps.append(p) }
    func drag(from a: Point, to b: Point, duration: Double, hold: Double) async throws { drags.append((a, b)) }
    func typeText(_ text: String) async throws { typed.append(text) }
    func press(_ key: NamedKey, modifiers: Modifiers) async throws { keys.append(key) }
    func goHome() async throws { homeCount += 1 }
    func appSwitcher() async throws {}
    func spotlight() async throws { spotlightCount += 1 }
    func controlCenter() async throws {}
    func launch(bundleId: String) async throws -> Bool { false }
}

final class ToolTests: XCTestCase {
    func makeTools() -> (IPhoneTools, FakePhone) {
        let phone = FakePhone()
        var config = ServerConfig()
        config.defaultScale = 2
        return (IPhoneTools(config: config, driver: phone), phone)
    }

    func text(_ r: ToolResult) -> String {
        r.content.compactMap { if case .text(let t) = $0 { return t } else { return nil } }.joined(separator: "\n")
    }

    func testScreenshotSetsCoordinateSpace() async throws {
        let (tools, phone) = makeTools()
        let shot = await tools.call(name: "iphone_screenshot", arguments: ["scale": 1])
        XCTAssertFalse(shot.isError, text(shot))
        guard case .image(let data, let mime) = shot.content.first else { return XCTFail("no image") }
        XCTAssertEqual(mime, "image/png")
        let img = try ImageCodec.decode(data)
        XCTAssertEqual(img.width, 300)
        XCTAssertEqual(img.height, 600)

        let tap = await tools.call(name: "iphone_tap", arguments: ["x": 150, "y": 150])
        XCTAssertFalse(tap.isError, text(tap))
        XCTAssertEqual(phone.taps.last, Point(x: 0.5, y: 0.25))

        let outside = await tools.call(name: "iphone_tap", arguments: ["x": 400, "y": 150])
        XCTAssertTrue(outside.isError)
    }

    func testTapBeforeScreenshotUsesDefaultScale() async throws {
        let (tools, phone) = makeTools()
        let r = await tools.call(name: "iphone_tap", arguments: ["x": 300, "y": 600])
        XCTAssertFalse(r.isError, text(r))
        XCTAssertEqual(phone.taps.last, Point(x: 0.5, y: 0.5))
    }

    func testJPEGAndMaxDimension() async throws {
        let (tools, _) = makeTools()
        let shot = await tools.call(name: "iphone_screenshot", arguments: ["format": "jpeg", "max_dimension": 300])
        guard case .image(let data, let mime) = shot.content.first else { return XCTFail("no image") }
        XCTAssertEqual(mime, "image/jpeg")
        let img = try ImageCodec.decode(data)
        XCTAssertEqual(img.height, 300)
        XCTAssertEqual(img.width, 150)
    }

    func testScrollAndSwipe() async throws {
        let (tools, phone) = makeTools()
        _ = await tools.call(name: "iphone_screenshot", arguments: [:])
        let r = await tools.call(name: "iphone_scroll", arguments: ["direction": "down"])
        XCTAssertFalse(r.isError, text(r))
        let (a, b) = phone.drags.last!
        XCTAssertGreaterThan(a.y, b.y, "scrolling down drags the finger up")
        XCTAssertEqual(a.x, 0.5, accuracy: 0.001)

        let s = await tools.call(name: "iphone_swipe", arguments: ["from_x": 0, "from_y": 0, "to_x": 600, "to_y": 1200])
        XCTAssertFalse(s.isError, text(s))
        XCTAssertEqual(phone.drags.last!.1, Point(x: 1, y: 1))

        let bad = await tools.call(name: "iphone_scroll", arguments: ["direction": "sideways"])
        XCTAssertTrue(bad.isError)
    }

    func testTypingKeysAndNavigation() async throws {
        let (tools, phone) = makeTools()
        _ = await tools.call(name: "iphone_type_text", arguments: ["text": "hello", "submit": true])
        XCTAssertEqual(phone.typed, ["hello"])
        XCTAssertEqual(phone.keys, [.return])
        let k = await tools.call(name: "iphone_press_key", arguments: ["key": "nope"])
        XCTAssertTrue(k.isError)
        _ = await tools.call(name: "iphone_home", arguments: [:])
        XCTAssertEqual(phone.homeCount, 1)
        let missing = await tools.call(name: "iphone_tap", arguments: ["x": 1])
        XCTAssertTrue(missing.isError)
        XCTAssertTrue(text(missing).contains("'y'"))
    }

    func testOpenAppByNameUsesSpotlight() async throws {
        let (tools, phone) = makeTools()
        let r = await tools.call(name: "iphone_open_app", arguments: ["name": "Settings"])
        XCTAssertFalse(r.isError, text(r))
        XCTAssertEqual(phone.spotlightCount, 1)
        XCTAssertEqual(phone.typed, ["Settings"])
        XCTAssertEqual(phone.keys, [.return])
    }

    func testReadScreenAndTapText() async throws {
        let (tools, phone) = makeTools()
        let r = await tools.call(name: "iphone_read_screen", arguments: [:])
        XCTAssertFalse(r.isError, text(r))
        XCTAssertTrue(text(r).contains("Settings"), text(r))

        let t = await tools.call(name: "iphone_tap_text", arguments: ["text": "wi-fi"])
        XCTAssertFalse(t.isError, text(t))
        let p = phone.taps.last!
        // "Wi-Fi" is drawn with its baseline at y = 300 of 600 points, starting at x = 40.
        XCTAssertEqual(p.y, 0.48, accuracy: 0.04)
        XCTAssertGreaterThan(p.x, 40.0 / 300)
        XCTAssertLessThan(p.x, 0.5)

        let none = await tools.call(name: "iphone_tap_text", arguments: ["text": "Bluetooth"])
        XCTAssertTrue(none.isError)
    }
}
