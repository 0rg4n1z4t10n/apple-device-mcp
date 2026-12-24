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

/// A small grayscale copy of a screen for measuring how far its content moved between two shots.
public struct ScrollMeter {
    public static let width = 72
    public let pixels: [UInt8]
    public let w: Int
    public let h: Int

    public init(pixels: [UInt8], w: Int, h: Int) {
        self.pixels = pixels
        self.w = w
        self.h = h
    }

    public init?(_ image: CGImage) {
        let w = Self.width
        let h = max(8, Int((Double(image.height) / Double(max(1, image.width)) * Double(w)).rounded()))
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
        self.init(pixels: buf, w: w, h: h)
    }

    @inline(__always) func at(_ x: Int, _ y: Int) -> Int { Int(pixels[y * w + x]) }

    /// How far the content moved from `before` to `self`, as a share of the screen's height (or
    /// width when horizontal): positive when the content moved up (or left). Nil when no shift
    /// matches the two shots well, as when a new screen opened. The top and bottom eighths, where
    /// bars stay put, are left out.
    public func shift(from before: ScrollMeter, horizontal: Bool) -> Double? {
        guard w == before.w, h == before.h else { return nil }
        let length = horizontal ? w : h
        let across = horizontal ? h : w
        let lo = horizontal ? 0 : h / 8, hi = horizontal ? w : h - h / 8
        func line(_ m: ScrollMeter, _ i: Int, _ j: Int) -> Int { horizontal ? m.at(i, j) : m.at(j, i) }
        func cost(_ d: Int) -> Double? {
            var total = 0, count = 0
            for i in lo..<hi {
                let k = i + d
                guard k >= lo, k < hi else { continue }
                for j in stride(from: 0, to: across, by: 1) {
                    total += abs(line(self, i, j) - line(before, k, j))
                }
                count += across
            }
            guard count >= (hi - lo) * across / 5 else { return nil }
            return Double(total) / Double(count)
        }
        let maxShift = (hi - lo) * 4 / 5
        var best: (d: Int, c: Double)?
        for d in -maxShift...maxShift {
            guard let c = cost(d) else { continue }
            if best == nil || c < best!.c - 0.01 || (abs(c - best!.c) <= 0.01 && abs(d) < abs(best!.d)) { best = (d, c) }
        }
        guard let best, best.c < 12 else { return nil }
        if let still = cost(0), still - best.c < 1.0 { return 0 }
        var d = Double(best.d)
        if let a = cost(best.d - 1), let b = cost(best.d + 1) {
            let curve = a - 2 * best.c + b
            if curve > 0 { d += max(-0.5, min(0.5, (a - b) / (2 * curve))) }
        }
        return d / Double(length)
    }
}
