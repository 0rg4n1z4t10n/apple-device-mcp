import Foundation
import MCPKit

/// An error whose message is shown to the agent as the tool result.
public struct ToolError: Error, LocalizedError, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}

/// Typed access to a tool call's arguments.
public struct Args {
    public let raw: [String: JSONValue]
    public init(_ raw: [String: JSONValue]) { self.raw = raw }

    public func has(_ key: String) -> Bool {
        if let v = raw[key], v != .null { return true }
        return false
    }

    public func double(_ key: String) throws -> Double? {
        guard let v = raw[key], v != .null else { return nil }
        guard let d = v.doubleValue, d.isFinite else { throw ToolError("'\(key)' must be a number.") }
        return d
    }

    public func requireDouble(_ key: String) throws -> Double {
        guard let d = try double(key) else { throw ToolError("Missing required argument '\(key)'.") }
        return d
    }

    public func int(_ key: String) throws -> Int? {
        guard let v = raw[key], v != .null else { return nil }
        guard let i = v.intValue else { throw ToolError("'\(key)' must be an integer.") }
        return i
    }

    public func string(_ key: String) throws -> String? {
        guard let v = raw[key], v != .null else { return nil }
        switch v {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        default: throw ToolError("'\(key)' must be a string.")
        }
    }

    public func requireString(_ key: String) throws -> String {
        guard let s = try string(key), !s.isEmpty else { throw ToolError("Missing required argument '\(key)'.") }
        return s
    }

    public func bool(_ key: String) throws -> Bool? {
        guard let v = raw[key], v != .null else { return nil }
        guard let b = v.boolValue else { throw ToolError("'\(key)' must be true or false.") }
        return b
    }

    public func strings(_ key: String) throws -> [String] {
        guard let v = raw[key], v != .null else { return [] }
        switch v {
        case .string(let s):
            return s.split(whereSeparator: { $0 == "," || $0 == "+" || $0 == " " }).map { String($0) }
        case .array(let a):
            return try a.map {
                guard let s = $0.stringValue else { throw ToolError("'\(key)' must be a list of strings.") }
                return s
            }
        default:
            throw ToolError("'\(key)' must be a list of strings.")
        }
    }
}
