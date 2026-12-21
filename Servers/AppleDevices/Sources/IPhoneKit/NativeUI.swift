import Foundation
import MCPKit

/// An element of the on-screen UI as XCTest sees it. `rect` is in device points.
public struct UIElement: Equatable, Sendable {
    public var type: String
    public var label: String?
    public var name: String?
    public var value: String?
    public var rect: Box
    public var enabled: Bool

    /// The text that best names this element.
    public var title: String? {
        for t in [label, name, value] {
            if let t, !t.trimmingCharacters(in: .whitespaces).isEmpty { return t }
        }
        return nil
    }

    /// JSON for the agent, with the tap point converted into screenshot pixels.
    public func json(scale: Double) -> JSONValue {
        var o: [String: JSONValue] = [
            "type": .string(type.replacingOccurrences(of: "XCUIElementType", with: "")),
            "x": .int(Int((rect.midX * scale).rounded())),
            "y": .int(Int((rect.midY * scale).rounded())),
            "box": [.int(Int((rect.x * scale).rounded())), .int(Int((rect.y * scale).rounded())),
                    .int(Int((rect.width * scale).rounded())), .int(Int((rect.height * scale).rounded()))],
        ]
        if let label, !label.isEmpty { o["label"] = .string(label) }
        if let name, !name.isEmpty, name != label { o["id"] = .string(name) }
        if let value, !value.isEmpty, value != label { o["value"] = .string(value) }
        if !enabled { o["enabled"] = false }
        return .object(o)
    }
}

/// Reads WebDriverAgent's `GET /source?format=json` tree.
public enum WDASource {
    /// Container types that only matter when they carry a label.
    static let structural: Set<String> = ["Application", "Window", "Other", "Group", "ScrollView", "Table", "CollectionView", "LayoutArea", "LayoutItem"]

    /// Flattens the tree into the elements worth showing: anything with text, plus interactive
    /// controls, that has a visible size on screen.
    public static func flatten(_ root: JSONValue, screen: Size? = nil, includeAll: Bool = false) -> [UIElement] {
        var out: [UIElement] = []
        func visit(_ node: JSONValue) {
            guard case .object(let o) = node else { return }
            let type = (o["type"]?.stringValue ?? o["elementType"]?.stringValue ?? "Other")
                .replacingOccurrences(of: "XCUIElementType", with: "")
            let r = o["rect"]
            let rect = Box(x: r?["x"]?.doubleValue ?? 0, y: r?["y"]?.doubleValue ?? 0,
                           width: r?["width"]?.doubleValue ?? 0, height: r?["height"]?.doubleValue ?? 0)
            let visible = o["isVisible"]?.boolValue ?? o["visible"]?.boolValue ?? true
            let e = UIElement(type: type,
                              label: o["label"]?.stringValue,
                              name: o["name"]?.stringValue,
                              value: o["value"]?.stringValue,
                              rect: rect,
                              enabled: o["isEnabled"]?.boolValue ?? o["enabled"]?.boolValue ?? true)
            var onScreen = rect.width > 0 && rect.height > 0 && visible
            if let screen {
                onScreen = onScreen && rect.x < screen.width && rect.y < screen.height && rect.x + rect.width > 0 && rect.y + rect.height > 0
            }
            if onScreen && (includeAll || e.title != nil || !structural.contains(type)) && type != "Application" {
                out.append(e)
            }
            for child in o["children"]?.arrayValue ?? [] { visit(child) }
        }
        visit(root)
        return out
    }

    /// Finds the element best matching `query` by label, identifier or value: exact beats prefix
    /// beats contains; `index` picks among equally good matches in tree order; `type` narrows it.
    public static func match(_ query: String, in elements: [UIElement], type: String? = nil, index: Int = 0) -> UIElement? {
        func norm(_ s: String) -> String {
            s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        }
        let q = norm(query)
        guard !q.isEmpty else { return nil }
        var pool = elements.filter { $0.rect.width > 0 && $0.rect.height > 0 }
        if let type, !type.isEmpty {
            let t = norm(type)
            pool = pool.filter { norm($0.type) == t }
        }
        let tiers: [(String) -> Bool] = [{ $0 == q }, { $0.hasPrefix(q) }, { $0.contains(q) }]
        for tier in tiers {
            var hits: [UIElement] = []
            for e in pool {
                let texts = [e.label, e.name, e.value].compactMap { $0 }.map(norm)
                if texts.contains(where: tier) { hits.append(e) }
            }
            // Prefer the innermost of nested duplicates (a cell and its label share text).
            if !hits.isEmpty {
                let list = innermost(hits)
                return index < list.count ? list[index] : nil
            }
        }
        return nil
    }
}

extension WDASource {
    /// Drops matches that contain a smaller match, keeping tree order.
    static func innermost(_ hits: [UIElement]) -> [UIElement] {
        var keep: [UIElement] = []
        for (i, h) in hits.enumerated() {
            var hasInner = false
            for (j, o) in hits.enumerated() where j != i {
                let smaller = o.rect.width * o.rect.height < h.rect.width * h.rect.height
                let inside = o.rect.midX >= h.rect.x && o.rect.midX <= h.rect.x + h.rect.width
                    && o.rect.midY >= h.rect.y && o.rect.midY <= h.rect.y + h.rect.height
                if smaller && inside {
                    hasInner = true
                    break
                }
            }
            if !hasInner { keep.append(h) }
        }
        return keep.isEmpty ? hits : keep
    }
}

/// Hardware buttons and locking.
public protocol ButtonControl: AnyObject {
    func pressButton(_ button: HardwareButton) async throws
    func setLocked(_ locked: Bool) async throws
}

/// Quitting apps and finding the frontmost one.
public protocol AppControl: AnyObject {
    func terminate(bundleId: String) async throws -> Bool
    func activeApp() async throws -> [String: JSONValue]
}

/// The accessibility tree and alerts, which XCTest (WebDriverAgent) provides.
public protocol NativeControl: ButtonControl, AppControl {
    func screenSize() async throws -> Size
    func uiTree() async throws -> [UIElement]
    func alert() async throws -> (text: String, buttons: [String])?
    func respondToAlert(accept: Bool, button: String?) async throws
}

public enum HardwareButton: String, CaseIterable, Sendable {
    case home, volumeUp = "volume_up", volumeDown = "volume_down"

    public static func parse(_ s: String) -> HardwareButton? {
        switch s.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_") {
        case "home": return .home
        case "volume_up", "volumeup", "vol_up", "up": return .volumeUp
        case "volume_down", "volumedown", "vol_down", "down": return .volumeDown
        default: return nil
        }
    }

    /// The name WebDriverAgent's pressButton takes.
    public var wdaName: String {
        switch self {
        case .home: return "home"
        case .volumeUp: return "volumeUp"
        case .volumeDown: return "volumeDown"
        }
    }
}
