import CoreGraphics
import Foundation
import ImageIO
import MCPKit

/// One frame of the phone screen. `size` is the phone screen in points (the natural tap space).
public struct Capture {
    public let image: CGImage
    public let size: Size

    public init(image: CGImage, size: Size) {
        self.image = image
        self.size = size
    }
}

/// A way of seeing and driving the phone. Every point passed to a driver is normalized:
/// (0, 0) is the top-left corner of the phone screen and (1, 1) the bottom-right.
public protocol PhoneDriver: AnyObject {
    var name: String { get }
    func status() async -> [String: JSONValue]
    func capture() async throws -> Capture
    func tap(at p: Point, count: Int) async throws
    func longPress(at p: Point, duration: Double) async throws
    func drag(from a: Point, to b: Point, duration: Double, hold: Double) async throws
    func scrollDrag(from a: Point, to b: Point) async throws
    func typeText(_ text: String) async throws
    func press(_ key: NamedKey, modifiers: Modifiers) async throws
    func pressCharacter(_ c: Character, modifiers: Modifiers) async throws
    func goHome() async throws
    func appSwitcher() async throws
    func spotlight() async throws
    func controlCenter() async throws
    /// Opens an app by bundle id directly, if the driver can; returns false if it can't.
    func launch(bundleId: String) async throws -> Bool
}

extension PhoneDriver {
    public func pressCharacter(_ c: Character, modifiers: Modifiers) async throws {
        guard modifiers.isEmpty else { throw ToolError("This route can't press letter keys with modifiers; Device Hub (iOS 27) can.") }
        try await typeText(String(c))
    }

    public func scrollDrag(from a: Point, to b: Point) async throws {
        try await drag(from: a, to: b, duration: 0.6, hold: 0.05)
    }
}

public enum ImageFormat: String, Sendable {
    case png, jpeg

    var uti: CFString { (self == .png ? "public.png" : "public.jpeg") as CFString }
    public var mimeType: String { self == .png ? "image/png" : "image/jpeg" }
}

public enum ImageCodec {
    public static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        if image.width == width && image.height == height { return image }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    public static func encode(_ image: CGImage, format: ImageFormat, quality: Double = 0.8) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, format.uti, 1, nil) else {
            throw ToolError("Couldn't create an image encoder.")
        }
        var props: [CFString: Any] = [:]
        if format == .jpeg { props[kCGImageDestinationLossyCompressionQuality] = min(max(quality, 0.1), 1.0) }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError("Couldn't encode the screenshot.") }
        return data as Data
    }

    public static func decode(_ data: Data) throws -> CGImage {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { throw ToolError("Couldn't decode the screenshot image.") }
        return img
    }
}
