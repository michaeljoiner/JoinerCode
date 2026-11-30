import Foundation
import JoinerProtocol

public struct GitHubCLI: Sendable {
    let git: Git
    public init(git: Git) { self.git = git }

    // MARK: Mapping (pure)

    struct PRJSON: Decodable {
        var number: Int
        var url: String
        var state: String
        var isDraft: Bool?
        var autoMergeRequest: AutoMerge?
        var statusCheckRollup: [Check]?
        var reviewDecision: String?
        var mergeable: String?
        var reviews: [Ignored]?
        var comments: [Ignored]?
        struct AutoMerge: Decodable { var enabledAt: String? }
        struct Ignored: Decodable {}
        struct Check: Decodable {
            var name: String?
            var context: String?
            var status: String?
            var conclusion: String?
            var state: String?
        }
    }

    public static func mapPR(json: String, now: Date = .now) -> PRStatus? {
        guard let pr = try? JSONDecoder().decode(PRJSON.self, from: Data(json.utf8)) else { return nil }
        return map(pr, now: now)
    }

    /// `gh pr list --json ...` output: the newest PR for the branch, or nil when the list is empty.
    public static func mapPRList(json: String, now: Date = .now) -> PRStatus? {
        guard let list = try? JSONDecoder().decode([PRJSON].self, from: Data(json.utf8)) else { return nil }
        // Prefer an open PR over older closed or merged ones for the same branch.
        let open = list.filter { $0.state.uppercased() == "OPEN" }
        guard let pr = open.max(by: { $0.number < $1.number }) ?? list.max(by: { $0.number < $1.number }) else { return nil }
        return map(pr, now: now)
    }

    static func map(_ pr: PRJSON, now: Date) -> PRStatus {
        var passed = 0, pending = 0, failing: [String] = []
        let checks = pr.statusCheckRollup ?? []
        for c in checks {
            let name = c.name ?? c.context ?? "check"
            let result = (c.conclusion ?? "").isEmpty ? (c.state ?? c.status ?? "").uppercased() : (c.conclusion ?? "").uppercased()
            switch result {
            case "SUCCESS", "NEUTRAL", "SKIPPED": passed += 1
            case "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR": failing.append(name)
            default: pending += 1
            }
        }
        let state: PRState
        switch pr.state.uppercased() {
        case "MERGED": state = .merged
        case "CLOSED": state = .closed
        default: state = (pr.isDraft ?? false) ? .draft : .open
        }
        let reviewCount = (pr.reviews?.count ?? 0) + (pr.comments?.count ?? 0)
        return PRStatus(number: pr.number, url: pr.url, state: state, checksPassed: passed, checksTotal: checks.count,
                        failing: failing, autoMerge: pr.autoMergeRequest != nil, updatedAt: now,
                        reviewDecision: pr.reviewDecision.flatMap { $0.isEmpty ? nil : $0 },
                        reviewCount: pr.reviews == nil && pr.comments == nil ? nil : reviewCount,
                        mergeable: pr.mergeable.flatMap { $0.isEmpty ? nil : $0 },
                        checksPending: pending)
    }

    // MARK: Commands

    /// Lean on purpose: this runs on every refresh of an open PR. Review and comment bodies are fetched
    /// only when someone asks for them (`reviewComments`); `reviewCount` stays nil here.
    static let prFields = "number,url,state,isDraft,autoMergeRequest,statusCheckRollup,reviewDecision,mergeable"

    /// The PR whose head is `branch`, whoever opened it (the agent with `gh pr create`, the user, or
    /// JoinerCode). Nil when there is none or `gh` is unavailable.
    public func status(cwd: String, branch: String) async -> PRStatus? {
        guard let r = try? await git.gh(["pr", "list", "--head", branch, "--state", "all", "--limit", "5",
                                         "--json", Self.prFields], cwd: cwd), r.ok else { return nil }
        return Self.mapPRList(json: r.out)
    }

    public func action(cwd: String, branch: String, action: PRAction, title: String?, body: String?) async throws -> PRStatus? {
        switch action {
        case .create:
            let push = try await git.run(["push", "-u", "origin", branch], cwd: cwd, timeout: 180)
            guard push.ok else { throw WorkspaceError.commandFailed(command: "git push", message: push.err.trimmed) }
            var args = ["pr", "create", "--head", branch]
            if let t = title, !t.isEmpty { args += ["--title", t, "--body", body ?? ""] } else { args.append("--fill") }
            try await ghChecked(args, cwd: cwd)
        case .enableAutoMerge:
            try await ghChecked(["pr", "merge", branch, "--auto", "--squash"], cwd: cwd)
        case .merge:
            try await ghChecked(["pr", "merge", branch, "--squash"], cwd: cwd)
        case .refresh, .fixChecks, .sendReviewComments, .archive:
            break
        }
        return await status(cwd: cwd, branch: branch)
    }

    private func ghChecked(_ args: [String], cwd: String) async throws {
        let r = try await git.gh(args, cwd: cwd)
        guard r.ok else {
            throw WorkspaceError.commandFailed(command: "gh " + args.prefix(2).joined(separator: " "),
                                               message: r.err.trimmed.isEmpty ? r.out.trimmed : r.err.trimmed)
        }
    }

    // MARK: Review comments

    struct ReviewsJSON: Decodable {
        var number: Int
        var reviews: [Review]?
        var comments: [Comment]?
        struct Author: Decodable { var login: String? }
        struct Review: Decodable { var author: Author?; var body: String?; var state: String?; var submittedAt: String? }
        struct Comment: Decodable { var author: Author?; var body: String?; var createdAt: String? }
    }

    struct LineCommentJSON: Decodable {
        var user: User?
        var body: String?
        var path: String?
        var line: Int?
        var originalLine: Int?
        var createdAt: String?
        struct User: Decodable { var login: String? }
        enum CodingKeys: String, CodingKey {
            case user, body, path, line
            case originalLine = "original_line"
            case createdAt = "created_at"
        }
    }

    /// The PR's reviews, conversation comments and line comments as one message for the agent. Nil when
    /// there is no PR or nothing to address.
    public func reviewComments(cwd: String, branch: String) async throws -> String? {
        guard let pr = await status(cwd: cwd, branch: branch) else { return nil }
        let view = try await git.gh(["pr", "view", String(pr.number), "--json", "number,reviews,comments"], cwd: cwd)
        guard view.ok else {
            throw WorkspaceError.commandFailed(command: "gh pr view", message: view.err.trimmed.isEmpty ? view.out.trimmed : view.err.trimmed)
        }
        let parsed = try? JSONDecoder().decode(ReviewsJSON.self, from: view.stdout)
        // Line comments need the REST API; gh fills in {owner}/{repo} from the checkout's remote.
        var lineComments: [LineCommentJSON] = []
        if let r = try? await git.gh(["api", "repos/{owner}/{repo}/pulls/\(pr.number)/comments?per_page=100"], cwd: cwd), r.ok {
            lineComments = (try? JSONDecoder().decode([LineCommentJSON].self, from: r.stdout)) ?? []
        }
        return Self.reviewMessage(pr: pr, reviews: parsed?.reviews ?? [], comments: parsed?.comments ?? [], lineComments: lineComments)
    }

    static func reviewMessage(pr: PRStatus, reviews: [ReviewsJSON.Review], comments: [ReviewsJSON.Comment],
                              lineComments: [LineCommentJSON], maxItems: Int = 40, maxBytes: Int = 16 * 1024) -> String? {
        func clean(_ s: String?) -> String { (s ?? "").trimmed }
        func who(_ s: String?) -> String { s.flatMap { $0.isEmpty ? nil : "@" + $0 } ?? "someone" }
        var items: [String] = []
        for r in reviews where !clean(r.body).isEmpty || r.state == "CHANGES_REQUESTED" {
            let verdict = r.state == "CHANGES_REQUESTED" ? " requested changes" : (r.state == "APPROVED" ? " approved" : "")
            items.append("- \(who(r.author?.login))\(verdict): \(clean(r.body).isEmpty ? "(no comment)" : clean(r.body))")
        }
        for c in lineComments where !clean(c.body).isEmpty {
            let at = c.path.map { p in p + ((c.line ?? c.originalLine).map { ":\($0)" } ?? "") } ?? "the diff"
            items.append("- \(at) (\(who(c.user?.login))): \(clean(c.body))")
        }
        for c in comments where !clean(c.body).isEmpty {
            items.append("- \(who(c.author?.login)) commented: \(clean(c.body))")
        }
        guard !items.isEmpty else { return nil }
        var lines = ["Review comments on your pull request #\(pr.number) (\(pr.url)). Address them, push, and reply on the PR if something should stay as it is:"]
        var size = lines[0].utf8.count
        for item in items.prefix(maxItems) {
            let line = item.count > 1500 ? String(item.prefix(1500)) + "…" : item
            if size + line.utf8.count > maxBytes { lines.append("- (more comments on the PR)"); break }
            lines.append(line); size += line.utf8.count + 1
        }
        if items.count > maxItems { lines.append("- (\(items.count - maxItems) more on the PR)") }
        return lines.joined(separator: "\n")
    }

    struct RunJSON: Decodable { var databaseId: Int; var conclusion: String? }

    public func failingChecksLog(cwd: String, branch: String) async -> String? {
        guard let list = try? await git.gh(["run", "list", "--branch", branch, "--json", "databaseId,conclusion", "--limit", "5"], cwd: cwd),
              list.ok, let runs = try? JSONDecoder().decode([RunJSON].self, from: list.stdout),
              let failed = runs.first(where: { ($0.conclusion ?? "").lowercased() == "failure" }),
              let log = try? await git.gh(["run", "view", String(failed.databaseId), "--log-failed"], cwd: cwd), log.ok
        else { return nil }
        return Self.tail(log.out)
    }

    static func tail(_ text: String, lines: Int = 200, maxBytes: Int = 20 * 1024) -> String? {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        var out = all.suffix(lines).joined(separator: "\n")
        if out.utf8.count > maxBytes {
            let bytes = Array(out.utf8.suffix(maxBytes))
            out = String(decoding: bytes, as: UTF8.self)
            if let nl = out.firstIndex(of: "\n") { out = String(out[out.index(after: nl)...]) }
        }
        return out.trimmed.isEmpty ? nil : out
    }
}
