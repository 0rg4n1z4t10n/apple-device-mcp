import Foundation

/// Keys an agent can press by name.
public enum NamedKey: String, CaseIterable, Sendable {
    case `return`, enter, tab, space, delete, forwardDelete = "forward_delete", escape
    case up, down, left, right, home, end, pageUp = "page_up", pageDown = "page_down"

    public static func parse(_ s: String) -> NamedKey? {
        let k = s.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        switch k {
        case "backspace": return .delete
        case "esc": return .escape
        case "arrow_up", "uparrow": return .up
        case "arrow_down", "downarrow": return .down
        case "arrow_left", "leftarrow": return .left
        case "arrow_right", "rightarrow": return .right
        case "pageup": return .pageUp
        case "pagedown": return .pageDown
        case "forwarddelete", "del": return .forwardDelete
        default: return NamedKey(rawValue: k)
        }
    }

    /// macOS virtual key code (these keys sit at the same place on every layout).
    public var keyCode: UInt16 {
        switch self {
        case .return: return 36
        case .enter: return 76
        case .tab: return 48
        case .space: return 49
        case .delete: return 51
        case .forwardDelete: return 117
        case .escape: return 53
        case .left: return 123
        case .right: return 124
        case .down: return 125
        case .up: return 126
        case .home: return 115
        case .end: return 119
        case .pageUp: return 116
        case .pageDown: return 121
        }
    }

    /// The string WebDriverAgent types for this key, where it has one.
    public var wdaString: String? {
        switch self {
        case .return, .enter: return "\n"
        case .tab: return "\t"
        case .space: return " "
        case .delete: return "\u{8}"
        case .forwardDelete: return "\u{7F}"
        default: return nil
        }
    }
}

public struct Modifiers: OptionSet, Sendable, Equatable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let command = Modifiers(rawValue: 1)
    public static let shift = Modifiers(rawValue: 2)
    public static let option = Modifiers(rawValue: 4)
    public static let control = Modifiers(rawValue: 8)

    public static func parse(_ names: [String]) throws -> Modifiers {
        var m: Modifiers = []
        for n in names {
            switch n.lowercased().trimmingCharacters(in: .whitespaces) {
            case "cmd", "command", "⌘", "meta", "super": m.insert(.command)
            case "shift", "⇧": m.insert(.shift)
            case "option", "opt", "alt", "⌥": m.insert(.option)
            case "control", "ctrl", "⌃": m.insert(.control)
            case "": continue
            default: throw ToolError("Unknown modifier '\(n)'. Use cmd, shift, option or control.")
            }
        }
        return m
    }
}

/// US ANSI key codes for printable characters, used when the live keyboard layout can't be read.
public enum ANSIKeyMap {
    static let unshifted: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
        "`": 50, " ": 49,
    ]
    static let shifted: [Character: Character] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
        "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";",
        "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]

    public static func lookup(_ c: Character) -> (keyCode: UInt16, shift: Bool)? {
        if let k = unshifted[c] { return (k, false) }
        if c.isUppercase, let lower = c.lowercased().first, let k = unshifted[lower] { return (k, true) }
        if let base = shifted[c], let k = unshifted[base] { return (k, true) }
        return nil
    }
}

/// Splits text into what is typed: runs of characters and the Return key for newlines.
public enum TypingPlan: Equatable, Sendable {
    case text(String)
    case key(NamedKey)

    public static func plan(_ text: String) -> [TypingPlan] {
        var out: [TypingPlan] = []
        var run = ""
        for ch in text {
            if ch == "\n" || ch == "\r\n" || ch == "\r" {
                if !run.isEmpty { out.append(.text(run)); run = "" }
                out.append(.key(.return))
            } else if ch == "\t" {
                if !run.isEmpty { out.append(.text(run)); run = "" }
                out.append(.key(.tab))
            } else {
                run.append(ch)
            }
        }
        if !run.isEmpty { out.append(.text(run)) }
        return out
    }
}
