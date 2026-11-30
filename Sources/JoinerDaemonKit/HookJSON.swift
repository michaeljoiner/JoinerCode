import Foundation
import Synchronization

/// One JSON parse per hook payload. A hook's bytes pass through several consumers on the daemon queue
/// (status, questions, subagents, the Reader, coordination), and each used to parse them again; a
/// PostToolUse can carry megabytes of tool output. Ask here instead of calling `JSONSerialization`.
enum HookJSON {
    private struct Entry: @unchecked Sendable {
        var payload: Data
        var object: [String: Any]?
    }
    private static let last = Mutex<Entry?>(nil)

    /// The payload as a JSON object, or nil when it isn't one. The most recent payload's result is kept,
    /// so repeated calls with the same bytes cost one comparison.
    static func object(_ payload: Data) -> [String: Any]? {
        if let hit = last.withLock({ e -> Entry? in e?.payload == payload ? e : nil }) { return hit.object }
        let parsed = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        last.withLock { $0 = Entry(payload: payload, object: parsed) }
        return parsed
    }

    /// Drops the kept payload (a multi-megabyte tool result shouldn't outlive its hook).
    static func forget() { last.withLock { $0 = nil } }
}
