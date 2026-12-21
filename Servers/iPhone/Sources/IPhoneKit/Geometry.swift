import Foundation

/// A rectangle in some coordinate space (top-left origin).
public struct Box: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
}

public struct Point: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct Size: Equatable, Sendable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// Converts points given in screenshot coordinates into another space (screen points for
/// iPhone Mirroring, device points for WebDriverAgent). The mapping is proportional, so taps
/// still land correctly if the window was resized after the screenshot was taken.
public enum CoordinateMapper {
    /// Allowed slack outside the image, in screenshot units, before a point is rejected.
    public static let tolerance = 2.0

    public static func map(_ p: Point, from space: Size, into target: Box) throws -> Point {
        guard space.width > 0, space.height > 0 else { throw ToolError("No screen size is known yet. Take a screenshot first.") }
        guard p.x >= -tolerance, p.y >= -tolerance,
              p.x <= space.width + tolerance, p.y <= space.height + tolerance
        else {
            throw ToolError(String(format: "Point (%.0f, %.0f) is outside the screen, which is %.0f×%.0f. Use coordinates from the latest screenshot.",
                                   p.x, p.y, space.width, space.height))
        }
        let cx = min(max(p.x, 0), space.width)
        let cy = min(max(p.y, 0), space.height)
        return Point(x: target.x + cx * target.width / space.width,
                     y: target.y + cy * target.height / space.height)
    }

    /// Evenly spaced points from `a` to `b`, including both ends.
    public static func path(from a: Point, to b: Point, steps: Int) -> [Point] {
        let n = max(1, steps)
        return (0...n).map { i in
            let t = Double(i) / Double(n)
            return Point(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
    }
}

/// A scroll gesture expressed as a finger drag in screenshot coordinates.
public enum ScrollDirection: String, CaseIterable, Sendable {
    case up, down, left, right

    /// Scrolling "down" reveals content below, so the finger moves up, as on a real phone.
    public func drag(center: Point, distance: Double) -> (from: Point, to: Point) {
        let h = distance / 2
        switch self {
        case .down: return (Point(x: center.x, y: center.y + h), Point(x: center.x, y: center.y - h))
        case .up: return (Point(x: center.x, y: center.y - h), Point(x: center.x, y: center.y + h))
        case .right: return (Point(x: center.x + h, y: center.y), Point(x: center.x - h, y: center.y))
        case .left: return (Point(x: center.x - h, y: center.y), Point(x: center.x + h, y: center.y))
        }
    }
}

/// Picks the output size of a screenshot so it stays within `maxDimension` pixels.
public enum ImageSizing {
    public static func outputSize(points: Size, scale: Double, maxDimension: Double?) -> (width: Int, height: Int) {
        var w = points.width * scale
        var h = points.height * scale
        if let maxDimension, maxDimension > 0, max(w, h) > maxDimension {
            let f = maxDimension / max(w, h)
            w *= f
            h *= f
        }
        return (max(1, Int(w.rounded())), max(1, Int(h.rounded())))
    }
}
