import Foundation

/// A failure the caller should see as `ok:false` text.
struct ToolError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// Typed accessor over a tool call's JSON arguments, with error messages an agent can act on.
struct ToolArgs: @unchecked Sendable {
    let raw: [String: Any]

    init(json: String) throws {
        let t = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t == "null" { raw = [:]; return }
        guard let data = t.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ToolError("Arguments must be a JSON object.")
        }
        raw = obj
    }

    init(_ raw: [String: Any]) { self.raw = raw }

    private func value(_ k: String) -> Any? {
        guard let v = raw[k], !(v is NSNull) else { return nil }
        return v
    }

    private static func typeName(_ v: Any) -> String {
        if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? "boolean" : "number" }
        if v is String { return "string" }
        if v is [Any] { return "array" }
        if v is [String: Any] { return "object" }
        return "unknown type"
    }

    private func wrong(_ k: String, _ expected: String, _ v: Any) -> ToolError {
        ToolError("Argument '\(k)' must be \(expected), got \(Self.typeName(v)).")
    }

    func has(_ k: String) -> Bool { value(k) != nil }

    func string(_ k: String) throws -> String {
        guard let s = try optString(k) else { throw ToolError("Missing required argument '\(k)' (string).") }
        return s
    }

    func optString(_ k: String) throws -> String? {
        guard let v = value(k) else { return nil }
        guard let s = v as? String else { throw wrong(k, "a string", v) }
        return s
    }

    func optBool(_ k: String) throws -> Bool? {
        guard let v = value(k) else { return nil }
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        throw wrong(k, "a boolean", v)
    }

    func bool(_ k: String, default d: Bool) throws -> Bool { try optBool(k) ?? d }

    func requiredBool(_ k: String) throws -> Bool {
        guard let b = try optBool(k) else { throw ToolError("Missing required argument '\(k)' (boolean).") }
        return b
    }

    func optDouble(_ k: String) throws -> Double? {
        guard let v = value(k) else { return nil }
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        throw wrong(k, "a number", v)
    }

    func double(_ k: String) throws -> Double {
        guard let d = try optDouble(k) else { throw ToolError("Missing required argument '\(k)' (number).") }
        return d
    }

    func optInt(_ k: String) throws -> Int? {
        guard let d = try optDouble(k) else { return nil }
        guard d.isFinite, abs(d) < 1e15 else { throw ToolError("Argument '\(k)' is out of range.") }
        return Int(d.rounded())
    }

    func int(_ k: String, default d: Int) throws -> Int { try optInt(k) ?? d }

    func stringArray(_ k: String) throws -> [String] {
        guard let v = value(k) else { return [] }
        guard let arr = v as? [Any] else { throw wrong(k, "an array of strings", v) }
        return try arr.map {
            guard let s = $0 as? String else { throw ToolError("Argument '\(k)' must contain only strings.") }
            return s
        }
    }
}

/// What a tool produces: MCP content blocks plus an ok flag.
struct ToolOutput: Sendable {
    enum Block: Sendable {
        case text(String)
        case image(Data, mimeType: String)
    }

    var ok: Bool
    var blocks: [Block]
    /// Machine-readable result as a JSON object string, for tools that declare an `outputSchema`.
    /// Sent inside the first text block's `_meta` (`joiner/structured`), which the MCP bridge lifts
    /// into `structuredContent`; anything else that reads the content array ignores it.
    var structuredJSON: String?

    init(ok: Bool, blocks: [Block], structuredJSON: String? = nil) {
        self.ok = ok; self.blocks = blocks; self.structuredJSON = structuredJSON
    }

    /// The text blocks joined, or nil when there are none.
    var text: String? {
        let parts = blocks.compactMap { if case .text(let t) = $0 { return t } else { return nil } }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// A text result with a structured copy. `object` must be JSON-serializable.
    static func structured(_ s: String, _ object: [String: Any]) -> ToolOutput {
        let json = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
        return ToolOutput(ok: true, blocks: [.text(s)], structuredJSON: json)
    }

    static func text(_ s: String) -> ToolOutput { ToolOutput(ok: true, blocks: [.text(s)]) }
    static func fail(_ s: String) -> ToolOutput { ToolOutput(ok: false, blocks: [.text(s)]) }
    static func result(_ ok: Bool, _ s: String) -> ToolOutput { ToolOutput(ok: ok, blocks: [.text(s)]) }

    /// MCP content array JSON.
    var contentJSON: String {
        var arr: [[String: Any]] = blocks.map {
            switch $0 {
            case .text(let t): return ["type": "text", "text": t]
            case .image(let d, let m): return ["type": "image", "data": d.base64EncodedString(), "mimeType": m]
            }
        }
        if let s = structuredJSON, let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)),
           let i = arr.firstIndex(where: { $0["type"] as? String == "text" }) {
            arr[i]["_meta"] = ["joiner/structured": obj]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let s = String(data: data, encoding: .utf8) else {
            return #"[{"type":"text","text":"Could not encode the tool result."}]"#
        }
        return s
    }
}

enum TextTools {
    /// Keeps the last `n` lines, noting how many were dropped.
    static func lastLines(_ text: String, _ n: Int) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = lines.last?.isEmpty == true ? Array(lines.dropLast()) : Array(lines)
        guard trimmed.count > n else { return trimmed.joined(separator: "\n") }
        return "(\(trimmed.count - n) older lines omitted)\n" + trimmed.suffix(n).joined(separator: "\n")
    }
}
