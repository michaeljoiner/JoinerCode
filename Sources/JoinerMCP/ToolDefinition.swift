import Foundation
import JoinerProtocol

public enum ToolGroup: String, Sendable, CaseIterable {
    case system, iosSimulator, android, xcode, browser, appStore, joiner
    /// v2: peers, board, claims, messages (always on). Coordinator-only tools are filtered by role.
    case coordination
    /// v2: changes, PR/CI, instruction proposals (always on).
    case workspace
    /// v2: computer use outside the browser (opt-in per project).
    case computer
    /// v2: tools that work on iOS and Android alike (UI tree, flows, logs, crashes, perf, store).
    case mobile

    /// Any of these project-level toggles enables the group. Empty means always on.
    public var enablingKinds: [ToolKind] {
        if self == .mobile { return [.iosSimulator, .androidEmulator] }
        return requiredKind.map { [$0] } ?? []
    }

    /// The project-level tool toggle that enables this group. Nil means always on.
    public var requiredKind: ToolKind? {
        switch self {
        case .system, .joiner, .coordination, .workspace: return nil
        case .iosSimulator, .xcode: return .iosSimulator
        case .android: return .androidEmulator
        case .browser: return .browser
        case .computer: return .computerUse
        case .mobile: return .iosSimulator
        case .appStore: return .appStoreConnect
        }
    }
}

public struct ToolAnnotations: Sendable, Hashable {
    public var readOnly: Bool
    public var destructive: Bool
    public var idempotent: Bool
    public var openWorld: Bool

    public static let readOnlyTool = ToolAnnotations(readOnly: true, destructive: false, idempotent: true, openWorld: false)
    public static let mutating = ToolAnnotations(readOnly: false, destructive: false, idempotent: false, openWorld: false)
    public static let idempotentMutating = ToolAnnotations(readOnly: false, destructive: false, idempotent: true, openWorld: false)
    public static let destructiveTool = ToolAnnotations(readOnly: false, destructive: true, idempotent: false, openWorld: false)

    var json: JSONValue {
        .object([
            "readOnlyHint": .bool(readOnly), "destructiveHint": .bool(destructive),
            "idempotentHint": .bool(idempotent), "openWorldHint": .bool(openWorld),
        ])
    }
}

public struct ToolDefinition: Sendable, Hashable {
    public var name: String
    public var title: String
    public var description: String
    public var group: ToolGroup
    public var inputSchema: JSONValue
    public var annotations: ToolAnnotations
    /// How long the bridge waits for the daemon before giving up.
    public var timeoutSeconds: Double
    /// JSON Schema of `structuredContent`, for tools whose results are lists an agent may want to read
    /// as data. Nil: text only.
    public var outputSchema: JSONValue? = nil
    /// Extra `_meta` on the `tools/list` entry, such as `anthropic/maxResultSizeChars`.
    public var meta: [String: JSONValue] = [:]

    /// The `tools/list` entry for this tool.
    public var mcpJSON: JSONValue {
        var o: [String: JSONValue] = [
            "name": .string(name), "title": .string(title), "description": .string(description),
            "inputSchema": inputSchema, "annotations": annotations.json,
        ]
        if let outputSchema { o["outputSchema"] = outputSchema }
        if !meta.isEmpty { o["_meta"] = .object(meta) }
        return .object(o)
    }

    /// The same tool with an output schema for its structured result.
    func output(_ schema: JSONValue) -> ToolDefinition { var t = self; t.outputSchema = schema; return t }

    /// The same tool with Claude Code's per-tool result size limit raised, so large results (images,
    /// trace summaries) stay inline instead of being written to a file.
    func maxResultChars(_ n: Int) -> ToolDefinition { var t = self; t.meta["anthropic/maxResultSizeChars"] = .int(n); return t }
}

/// `{"type": "object", "properties": {key: {"type": "array", "items": {...}}}, "required": [key]}` for list results.
func listOutput(_ key: String, item: [String: String], required: [String], extra: [String: JSONValue] = [:]) -> JSONValue {
    let props = item.mapValues { JSONValue.object(["type": .string($0)]) }
    var top: [String: JSONValue] = [key: .object(["type": .string("array"), "items": .object([
        "type": .string("object"), "properties": .object(props), "required": .array(required.map(JSONValue.string)),
    ])])]
    for (k, v) in extra { top[k] = v }
    return .object(["type": .string("object"), "properties": .object(top),
                    "required": .array(([key] + extra.keys.sorted()).map(JSONValue.string))])
}
