import CoreGraphics
import Foundation

/// A tiny grayscale copy of a screen, for telling whether the screen changed.
public struct Thumbnail: Equatable {
    public static let width = 36
    public static let height = 78
    public let pixels: [UInt8]

    public init(pixels: [UInt8]) {
        self.pixels = pixels
    }

    public init?(_ image: CGImage) {
        let w = Self.width, h = Self.height
        var buf = [UInt8](repeating: 0, count: w * h)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        pixels = buf
    }

    /// True when nearly the whole screen is black, as it is while an app is still launching.
    public var isMostlyBlack: Bool {
        guard !pixels.isEmpty else { return false }
        return Double(pixels.filter { $0 < 16 }.count) / Double(pixels.count) > 0.97
    }

    /// Share of the image that differs, from 0 (identical) to 1. Small per-pixel noise is ignored.
    public func difference(to other: Thumbnail) -> Double {
        guard pixels.count == other.pixels.count, !pixels.isEmpty else { return 1 }
        var changed = 0
        for i in 0..<pixels.count where abs(Int(pixels[i]) - Int(other.pixels[i])) > 12 {
            changed += 1
        }
        return Double(changed) / Double(pixels.count)
    }
}

/// What iphone_wait_for waits for.
public enum WaitCondition: Equatable {
    case textAppears(String)
    case textDisappears(String)
    case changes
    case settles

    /// Changes smaller than this share of the screen (a blinking cursor, a clock tick) don't count.
    public static let changeThreshold = 0.01
}
