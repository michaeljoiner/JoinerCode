import Foundation

/// One role's launch choices for a harness. Every field is optional: nil inherits from the next level
/// (project, then global, then `HarnessLaunchDefaults.builtin`). An empty model or effort, or a window
/// of 0, is an explicit "harness default": nothing is passed and the harness decides.
public struct RoleLaunchDefaults: Codable, Sendable, Hashable {
    public var model: String?
    public var effort: String?
    /// Auto-compact window in tokens (Claude `--autocompact`).
    public var compactWindow: Int?

    public init(model: String? = nil, effort: String? = nil, compactWindow: Int? = nil) {
        self.model = model; self.effort = effort; self.compactWindow = compactWindow
    }

    public var isEmpty: Bool { model == nil && effort == nil && compactWindow == nil }
}

/// Launch defaults for one harness, per role. Stored globally (`HarnessInfo.launchDefaults`, kept by the
/// daemon) and per project (`Project.launchDefaults`).
public struct HarnessLaunchDefaults: Codable, Sendable, Hashable {
    public var worker: RoleLaunchDefaults?
    public var coordinator: RoleLaunchDefaults?
    /// Model of the read-only `scout` subagent Claude workers get. Nil inherits, empty turns it off.
    public var scoutModel: String?
    /// Small model that names this harness's agents from what they are doing. Nil inherits (in the end
    /// `builtinTitleModel`), empty turns automatic naming off for this harness.
    public var titleModel: String?
    /// Where new sessions of this harness start: `"chat"` or `"terminal"` (`startInChoices`). Nil inherits
    /// (project, then global, then the daemon's policy). Older daemons ignore it.
    public var startIn: String?
    /// How much a Claude agent is told at the start about skills and connectors: `"lean"` or `"full"`
    /// (`listingChoices`). Nil inherits (project, then global, then lean). Older daemons ignore it.
    public var listings: String?

    public init(worker: RoleLaunchDefaults? = nil, coordinator: RoleLaunchDefaults? = nil, scoutModel: String? = nil,
                titleModel: String? = nil, startIn: String? = nil, listings: String? = nil) {
        self.worker = worker; self.coordinator = coordinator; self.scoutModel = scoutModel; self.titleModel = titleModel
        self.startIn = startIn; self.listings = listings
    }

    /// The values `startIn` accepts.
    public static let startInChat = "chat"
    public static let startInTerminal = "terminal"
    public static let startInChoices = [startInChat, startInTerminal]

    /// The values `listings` accepts.
    public static let listingsLean = "lean"
    public static let listingsFull = "full"
    public static let listingChoices = [listingsLean, listingsFull]

    /// The naming model when nothing is set: each provider's small, cheap one (checked on this Mac
    /// 2026-11-14: `claude --help` aliases, `~/.codex/models_cache.json`; `agy models` 2026-12-21). Nil: the harness
    /// has no one-shot mode JoinerCode drives, so its agents are named through Claude when it can.
    public static func builtinTitleModel(_ harness: HarnessID) -> String? {
        switch harness {
        case "claude": "haiku"
        case "codex": "gpt-6-luna"
        case "agy": "gemini-4-hydrogen-low"
        default: nil
        }
    }

    public func role(_ r: SessionRole) -> RoleLaunchDefaults? { r == .coordinator ? coordinator : worker }

    public mutating func setRole(_ r: SessionRole, _ d: RoleLaunchDefaults?) {
        let v = d?.isEmpty == true ? nil : d
        if r == .coordinator { coordinator = v } else { worker = v }
    }

    public var isEmpty: Bool {
        (worker?.isEmpty ?? true) && (coordinator?.isEmpty ?? true) && scoutModel == nil && titleModel == nil
            && startIn == nil && listings == nil
    }

    /// What JoinerCode uses when nothing else is set. Only Claude has built-in choices.
    public static func builtin(_ harness: HarnessID) -> HarnessLaunchDefaults {
        guard harness == "claude" else { return HarnessLaunchDefaults() }
        return HarnessLaunchDefaults(
            worker: RoleLaunchDefaults(model: "opus", effort: "medium", compactWindow: 250_000),
            // Like Claude Code Projects: the coordinator mostly routes and decides, so low effort; the
            // workers do the thinking. Sessions keep the model they started with; the Mac app offers
            // "Use Default Model" on one that differs.
            coordinator: RoleLaunchDefaults(model: "opus", effort: "low", compactWindow: 150_000),
            scoutModel: "sonnet")
    }

    /// Why these defaults can't be saved, or nil. Empty strings and a window of 0 mean "harness default".
    public func problem(effortLevels: [String]) -> String? {
        for r in [worker, coordinator].compactMap({ $0 }) {
            if let m = r.model, !m.isEmpty, !ModelChoice.isValidID(m) { return "not a model id: \(m)" }
            if let e = r.effort, !e.isEmpty, !effortLevels.contains(e) { return "not an effort level: \(e)" }
            if let w = r.compactWindow, w != 0, !Self.compactWindowRange.contains(w) {
                return "compaction window must be between 100k and 1M tokens"
            }
        }
        if let m = scoutModel, !m.isEmpty, !ModelChoice.isValidID(m) { return "not a model id: \(m)" }
        if let m = titleModel, !m.isEmpty, !ModelChoice.isValidID(m) { return "not a model id: \(m)" }
        if let s = startIn, !s.isEmpty, !Self.startInChoices.contains(s) { return "start in must be chat or terminal" }
        if let l = listings, !l.isEmpty, !Self.listingChoices.contains(l) { return "listings must be lean or full" }
        return nil
    }

    /// Claude accepts 100k to 1M (`claude --help`, 2.1.322).
    public static let compactWindowRange = 100_000...1_000_000
    /// Choices the Mac app offers.
    public static let compactWindowChoices = [150_000, 200_000, 250_000, 300_000, 400_000, 500_000]
}

/// The model, effort, compaction window and scout model one launch ends up with. Nil: pass nothing.
public struct ResolvedLaunchChoice: Sendable, Equatable {
    public var model: String?
    public var effort: String?
    public var compactWindow: Int?
    public var scoutModel: String?

    public init(model: String? = nil, effort: String? = nil, compactWindow: Int? = nil, scoutModel: String? = nil) {
        self.model = model; self.effort = effort; self.compactWindow = compactWindow; self.scoutModel = scoutModel
    }
}

public enum LaunchDefaultsResolver {
    /// Resolution order per field: the explicit choice for this launch (the picker, `agent_spawn`), the
    /// project's default for the role, the global default for the role, then `HarnessLaunchDefaults.builtin`.
    /// Explicit nil means "not chosen"; explicit empty means "harness default".
    public static func resolve(harness: HarnessID, role: SessionRole, explicitModel: String? = nil,
                               explicitEffort: String? = nil, project: HarnessLaunchDefaults?,
                               global: HarnessLaunchDefaults?) -> ResolvedLaunchChoice {
        let levels = [project, global, HarnessLaunchDefaults.builtin(harness)]
        let roles = levels.map { $0?.role(role) }
        func pick(_ explicit: String?, _ field: (RoleLaunchDefaults) -> String?) -> String? {
            let chosen = explicit ?? roles.compactMap { $0.flatMap(field) }.first
            guard let chosen, !chosen.isEmpty else { return nil }
            return chosen
        }
        let model = pick(explicitModel, \.model).flatMap { ModelChoice.isValidID($0) ? $0 : nil }
        let effort = pick(explicitEffort, \.effort)
        let window = roles.lazy.compactMap { $0?.compactWindow }.first
            .flatMap { HarnessLaunchDefaults.compactWindowRange.contains($0) ? $0 : nil }
        let scout = levels.lazy.compactMap { $0?.scoutModel }.first
            .flatMap { !$0.isEmpty && ModelChoice.isValidID($0) ? $0 : nil }
        return ResolvedLaunchChoice(model: model, effort: effort, compactWindow: window, scoutModel: scout)
    }

    /// The model that names `harness`'s agents: the project's choice, the global one, then the built-in.
    /// Nil when naming is off for it (an empty choice) or it has no default.
    public static func titleModel(harness: HarnessID, project: HarnessLaunchDefaults?, global: HarnessLaunchDefaults?) -> String? {
        let chosen = [project, global].lazy.compactMap { $0?.titleModel }.first ?? HarnessLaunchDefaults.builtinTitleModel(harness)
        guard let chosen, !chosen.isEmpty, ModelChoice.isValidID(chosen) else { return nil }
        return chosen
    }

    /// Whether an agent starts with the short listings (`HarnessLaunchDefaults.listings`): the project's choice,
    /// then the global one, then yes. An empty or unknown value counts as not set.
    public static func leanListings(project: HarnessLaunchDefaults?, global: HarnessLaunchDefaults?) -> Bool {
        [project, global].lazy.compactMap { $0?.listings }.first { HarnessLaunchDefaults.listingChoices.contains($0) }
            != HarnessLaunchDefaults.listingsFull
    }

    /// Where a new session of the harness starts by the owner's choice: the project's `startIn`, then the
    /// global one. Nil when neither is set, or the first one set is empty (an explicit "use the policy") or
    /// unknown: the daemon's policy decides.
    public static func startIn(project: HarnessLaunchDefaults?, global: HarnessLaunchDefaults?) -> String? {
        guard let chosen = [project, global].lazy.compactMap({ $0?.startIn }).first,
              HarnessLaunchDefaults.startInChoices.contains(chosen) else { return nil }
        return chosen
    }
}
