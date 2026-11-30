import Foundation
import JoinerProtocol

// Merge overlap early warning. At a worker's turn end (Stop) its branch is merged in memory
// (`git merge-tree --write-tree`, no working tree or index touched) against its base and against every
// other live worker's branch in the project. Paths that would conflict are kept beside the file claims
// (`CoordinationStore.mergeOverlaps`), shown in peers_list, and reported once per change in the
// Coordinator's next digest ("shop and mowers both changed Foo.swift; merging will conflict").
// Only committed work is seen: uncommitted edits in a worktree are not part of the branch yet.

/// Adopted by a `WorkspaceService` that can merge branches in memory. Without it there is no warning.
public protocol MergeOverlapService: Sendable {
    /// Paths that conflict when `ours` and `theirs` merge, run in the checkout at `cwd`. Empty when they
    /// merge cleanly; nil when git couldn't tell (not a worktree, git busy, timed out, unknown ref).
    func mergeConflicts(cwd: String, ours: String, theirs: String) async -> [String]?
}

/// Two branches that conflict: a worker's and another worker's (`other`), or its base (`other` nil).
struct MergeOverlap: Equatable {
    var session: SessionID
    var other: SessionID?
    /// The other branch or the base ref, for display.
    var against: String
    var paths: [String]
    var at: Date

    func involves(_ sid: SessionID) -> Bool { session == sid || other == sid }

    /// One key per pair, the same from either side.
    static func key(_ a: SessionID, _ other: SessionID?, base: String) -> String {
        guard let other else { return a + "|base:" + base }
        return [a, other].sorted().joined(separator: "|")
    }
}

/// The digest line and peers_list text for overlaps.
enum MergeOverlapText {
    static let maxPaths = 5

    static func paths(_ p: [String]) -> String {
        p.prefix(maxPaths).joined(separator: ", ") + (p.count > maxPaths ? " and \(p.count - maxPaths) more" : "")
    }

    /// "shop and mowers both changed Foo.swift; merging will conflict".
    static func digestLine(title: String, against: String, isBase: Bool, paths p: [String]) -> String {
        let who = isBase ? "\(title)'s branch and \(against)" : "\(title) and \(against)"
        return "\(who) both changed \(paths(p)); merging will conflict"
    }
}

extension Daemon {
    /// Turn ends closer together than this don't check again.
    static let mergeCheckMinInterval: TimeInterval = 30

    var mergeOverlapService: MergeOverlapService? { workspace as? MergeOverlapService }

    /// At a worker's turn end: checks its branch against its base and the other workers' branches, off
    /// the daemon queue, one check per session at a time.
    func scheduleMergeCheck(_ sid: SessionID, now: Date = Date()) {
        guard let svc = mergeOverlapService, let s = sessions[sid], let wt = s.worktree, !s.isCoordinator,
              !coord.extras.mergeChecking.contains(sid) else { return }
        if let last = coord.extras.mergeCheckedAt[sid], now.timeIntervalSince(last) < Self.mergeCheckMinInterval { return }
        let others: [(id: SessionID, branch: String)] = sessions.values
            .filter { $0.id != sid && $0.projectID == s.projectID && !$0.isCoordinator && $0.state != .exited }
            .compactMap { o in o.worktree.flatMap { $0.branch == wt.branch ? nil : (o.id, $0.branch) } }
            .sorted { $0.id < $1.id }
        coord.extras.mergeChecking.insert(sid)
        coord.extras.mergeCheckedAt[sid] = now
        Task {
            var results: [(other: SessionID?, against: String, paths: [String]?)] = []
            let base = await svc.mergeConflicts(cwd: wt.path, ours: wt.branch, theirs: wt.baseRef)
            results.append((nil, wt.baseRef, base))
            // nil: git couldn't tell (busy, not a worktree); the others would fail the same way.
            if base != nil {
                for o in others {
                    results.append((o.id, o.branch, await svc.mergeConflicts(cwd: wt.path, ours: wt.branch, theirs: o.branch)))
                }
            }
            let done = results
            self.queue.async {
                self.coord.extras.mergeChecking.remove(sid)
                self.applyMergeCheck(sid, done)
            }
        }
    }

    /// Records what one check found. A new or changed conflict goes to the Coordinator's digest; a pair
    /// that now merges cleanly is dropped quietly.
    func applyMergeCheck(_ sid: SessionID, _ results: [(other: SessionID?, against: String, paths: [String]?)],
                         now: Date = Date()) {
        guard let s = sessions[sid], s.worktree != nil else { return }
        for r in results {
            guard let paths = r.paths else { continue }
            let key = MergeOverlap.key(sid, r.other, base: r.against)
            let old = coord.store.mergeOverlaps[key]
            if paths.isEmpty {
                if old != nil { coord.store.mergeOverlaps[key] = nil; log("merge check \(s.title): clean against \(r.against) now") }
                continue
            }
            let sorted = paths.sorted()
            let otherTitle = r.other.flatMap { sessions[$0]?.title } ?? r.against
            coord.store.mergeOverlaps[key] = MergeOverlap(session: sid, other: r.other, against: r.against, paths: sorted, at: now)
            guard old?.paths != sorted else { continue }
            log("merge check \(s.title): \(sorted.count) conflicting path(s) with \(otherTitle)")
            enqueueDigest(s.projectID, DigestEvent(key: "merge:" + key, title: s.title,
                                                   kind: .mergeConflict(with: otherTitle, isBase: r.other == nil, paths: sorted)))
        }
    }

    /// The session is gone or off its branch: its overlaps go.
    func dropMergeOverlaps(_ sid: SessionID) {
        coord.store.mergeOverlaps = coord.store.mergeOverlaps.filter { !$0.value.involves(sid) }
        coord.extras.mergeCheckedAt[sid] = nil
    }

    /// peers_list text for one session: "Foo.swift with mowers; Bar.swift with origin/main".
    func mergeOverlapText(for sid: SessionID) -> String? {
        let mine = coord.store.mergeOverlaps.values.filter { $0.involves(sid) }.sorted { $0.against < $1.against }
        guard !mine.isEmpty else { return nil }
        return mine.map { o in
            let with: String
            if o.other == nil { with = o.against }
            else if o.session == sid { with = o.other.flatMap { sessions[$0]?.title } ?? o.against }
            else { with = sessions[o.session]?.title ?? o.session }
            return MergeOverlapText.paths(o.paths) + " with " + with
        }.joined(separator: "; ")
    }
}
