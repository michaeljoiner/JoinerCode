import Foundation
import JoinerProtocol

/// Where the Changes pane gets its diff from.
enum ChangesSource: String, CaseIterable, Identifiable {
    case thisTurn, uncommitted, vsBase, checkpoints
    var id: String { rawValue }
    var title: String {
        switch self {
        case .thisTurn: "This turn"
        case .uncommitted: "Uncommitted"
        case .vsBase: "Vs base"
        case .checkpoints: "Checkpoints"
        }
    }
}

/// One file's part of a multi-file unified diff.
struct DiffSection: Equatable {
    var change: FileChange
    var text: String
}

enum DiffSplitter {
    /// Splits `git diff` output into files. Counts come from the hunks, so no second git call is needed.
    static func split(_ diff: String) -> [DiffSection] {
        var sections: [DiffSection] = []
        var path = "", oldPath: String?
        var kind: FileChangeKind = .modified
        var adds = 0, dels = 0, binary = false, inHunk = false
        var body: [Substring] = []

        func flush() {
            guard !path.isEmpty else { return }
            let change = FileChange(path: path, oldPath: oldPath, kind: kind, insertions: adds, deletions: dels, binary: binary)
            sections.append(DiffSection(change: change, text: body.joined(separator: "\n")))
        }

        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                flush()
                body = [line]
                adds = 0; dels = 0; binary = false; inHunk = false; kind = .modified; oldPath = nil
                // "diff --git a/old b/new": the new name follows the last " b/".
                if let r = line.range(of: " b/", options: .backwards) { path = String(line[r.upperBound...]) } else { path = "" }
                continue
            }
            body.append(line)
            if inHunk {
                if line.hasPrefix("+") { adds += 1 } else if line.hasPrefix("-") { dels += 1 }
            } else if line.hasPrefix("@@") {
                inHunk = true
            } else if line.hasPrefix("new file mode") {
                kind = .added
            } else if line.hasPrefix("deleted file mode") {
                kind = .deleted
            } else if line.hasPrefix("rename from ") {
                kind = .renamed; oldPath = String(line.dropFirst("rename from ".count))
            } else if line.hasPrefix("Binary files") {
                binary = true
            }
        }
        flush()
        return sections
    }
}

/// Inline review comments waiting to be sent to the agent.
enum ReviewDraft {
    /// "Sources/A.swift:12", with "(old)" for a line that only exists before the change.
    static func chipLabel(_ c: ReviewComment) -> String {
        let name = (c.path as NSString).lastPathComponent
        return "\(name):\(c.line)\(c.onOldSide ? " (old)" : "")"
    }
}

extension TurnCheckpointSummary {
    /// "3 files, +40 \u{2212}12" when the daemon computed the stat.
    var statLine: String {
        guard let files = filesChanged else { return "" }
        var s = "\(files) file\(files == 1 ? "" : "s")"
        if let a = additions { s += ", +\(a)" }
        if let d = deletions { s += " \u{2212}\(d)" }
        return s
    }
}

/// Why rewind is unavailable, or nil when it is allowed. The daemon checks again before touching any file.
func rewindDisabledReason(for session: Session) -> String? {
    if session.state == .exited { return "This session has ended, so there is nothing to rewind." }
    if session.driverCapabilities?.resume != true {
        return "Rewind is off for this agent. It can't roll its conversation back, and changing files without that would leave the two out of sync."
    }
    return nil
}
