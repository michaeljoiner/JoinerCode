import Foundation

/// One block of an MCP tool result.
public enum ContentBlock: Sendable, Hashable {
    case text(String)
    case image(base64: String, mimeType: String)

    public var json: JSONValue {
        switch self {
        case .text(let t): return .object(["type": .string("text"), "text": .string(t)])
        case .image(let d, let m): return .object(["type": .string("image"), "data": .string(d), "mimeType": .string(m)])
        }
    }

    /// Accepts any MCP content block; unknown block types degrade to their JSON as text.
    public static func from(_ v: JSONValue) -> ContentBlock {
        switch v["type"]?.stringValue {
        case "text": return .text(v["text"]?.stringValue ?? "")
        case "image":
            if let d = v["data"]?.stringValue { return .image(base64: d, mimeType: v["mimeType"]?.stringValue ?? "image/png") }
            return .text(v.jsonString)
        default: return .text(v.jsonString)
        }
    }
}

public struct ToolCallResult: Sendable, Hashable {
    public var ok: Bool
    public var content: [ContentBlock]
    /// `structuredContent` for tools with an `outputSchema`.
    public var structured: JSONValue?

    public init(ok: Bool, content: [ContentBlock], structured: JSONValue? = nil) {
        self.ok = ok; self.content = content; self.structured = structured
    }
    public static func text(_ s: String, ok: Bool = true) -> ToolCallResult { .init(ok: ok, content: [.text(s)]) }
    public static func failure(_ s: String) -> ToolCallResult { .init(ok: false, content: [.text(s)]) }

    /// Builds a result from the daemon's `contentJSON` (an MCP content array).
    /// A block may carry the structured result in `_meta["joiner/structured"]` (see the router's `ToolOutput`).
    public static func fromContentJSON(_ json: String, ok: Bool) -> ToolCallResult {
        if let arr = JSONValue.parse(json)?.arrayValue {
            let structured = arr.lazy.compactMap { $0["_meta"]?["joiner/structured"] }.first { $0.objectValue != nil }
            return .init(ok: ok, content: arr.map(ContentBlock.from), structured: structured)
        }
        return .init(ok: ok, content: [.text(json)])
    }
}

/// Executes JoinerCode tools. The production implementation forwards to the daemon.
public protocol ToolBackend: Sendable {
    func call(name: String, argumentsJSON: String) async -> ToolCallResult
}
