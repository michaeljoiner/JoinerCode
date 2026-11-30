import Foundation
import JoinerProtocol

// Scout handoff before a spawned worker starts: the worker's first step is to map the task (with its
// `scout` subagent when it has one) and save a short handoff on the board task, so the coordinator and
// the verifier can read it without the worker's transcript. Done inside the worker, not as a separate
// session: one cold start fewer, and the scout's search stays out of the worker's main context.
extension Daemon {
    /// A brief this short that already names its files needs no map first.
    static let scoutShortBrief = 400

    /// Whether a spawn gets the scout handoff step. An explicit `scout` argument wins; then the project
    /// setting (off skips it); then a trivial task or a short brief that names its files skips it.
    static func wantsScout(explicit: Bool?, prompt: String, task: BoardTask?, setting: ProjectVerificationSettings?) -> Bool {
        if let explicit { return explicit }
        if setting?.scoutHandoff == false { return false }
        if task?.trivial == true { return false }
        if prompt.count < scoutShortBrief, namesFile(prompt) { return false }
        return true
    }

    /// The text names a file or folder: a path with a slash, or a name with a source-like extension.
    static func namesFile(_ text: String) -> Bool {
        let ext = "swift|kt|kts|java|ts|tsx|js|jsx|mjs|py|rb|go|rs|c|h|m|mm|cpp|hpp|cs|md|json|ya?ml|toml|sh|gradle|xml|plist|html|css|sql"
        let patterns = [#"[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+"#, #"\b[A-Za-z0-9_-]+\.(?:"# + ext + #")\b"#]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    /// The worker has the `scout` subagent: Claude with a scout model in its launch defaults
    /// (`SessionIntegration.scoutArgs` gives it `--agents` only then).
    func hasScoutAgent(harness: HarnessID, project: Project) -> Bool {
        let h = HarnessRetirement.current(harness)
        guard h == "claude" else { return false }
        return LaunchDefaultsResolver.resolve(harness: h, role: .worker, project: project.launchDefaults?[h],
                                              global: harnessInfos.first { $0.id == h }?.launchDefaults).scoutModel != nil
    }

    /// Longest handoff kept on a task.
    static let handoffLimit = 6000

    /// A task with its handoff set from `task_update`. The assignee, the caller of an unassigned task or
    /// the coordinator may write it. Returns the changed task (not stored yet) or why not.
    func withHandoff(_ text: String, _ task: BoardTask, by s: Session) -> Result<BoardTask, TaskFailure> {
        var t = task
        if !s.isCoordinator, let a = t.assignee, a != s.id, !holderIsGone(a) { return .failure(.notYours) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        t.handoff = trimmed.isEmpty ? nil : String(trimmed.prefix(Self.handoffLimit))
        t.updatedAt = .now
        return .success(t)
    }
}
