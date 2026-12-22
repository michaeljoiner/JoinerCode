import Foundation

/// Which agents can be a project's coordinator. A coordinator plans and delegates and must not be able to
/// change files, so an agent is on this list only when JoinerCode can keep it read-only and give it
/// JoinerCode's own tools (`CoordinatorFence` in JoinerHarness, `CoordinatorTools` for Claude).
public enum CoordinatorHarness {
    /// In the order the launchers offer them; the first installed one is the default.
    public static let ids: [HarnessID] = ["claude", "codex", "opencode2", "pi"]

    public static func supports(_ harness: HarnessID) -> Bool { ids.contains(HarnessRetirement.current(harness)) }

    /// Why `harness` can't coordinate, for the owner. Nil when it can.
    public static func refusal(_ harness: HarnessID, name: String? = nil) -> String? {
        guard !supports(harness) else { return nil }
        return "\(name ?? harness) can't be the project coordinator: JoinerCode can't keep it read-only. "
            + "Use Claude Code, Codex, OpenCode 2 or Pi."
    }

    /// The agents a launcher offers for a coordinator, default first.
    public static func choices(_ harnesses: [HarnessInfo]) -> [HarnessInfo] {
        harnesses.filter { $0.installed && $0.coordinates }.sorted { rank($0.id) < rank($1.id) }
    }

    private static func rank(_ id: HarnessID) -> Int { ids.firstIndex(of: id) ?? ids.count }
}

public extension HarnessInfo {
    /// Older daemons don't say, and only take Claude Code.
    var coordinates: Bool { canCoordinate ?? (id == "claude") }
}
