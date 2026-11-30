import Foundation
import JoinerProtocol

/// `.editProposal`: the user changes a proposal before approving it. Only the parts the user can
/// sensibly change are taken from the edit; everything that identifies the proposal stays.
enum ProposalEdit {
    /// The proposal with `edited`'s title, body, tasks, agents and diff applied, or why not.
    static func apply(_ edited: Proposal, to current: Proposal) -> Result<Proposal, ProposalEditError> {
        guard current.state == .open else { return .failure(.notOpen) }
        let title = edited.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return .failure(.emptyTitle) }
        var p = current
        p.title = title
        p.body = edited.body
        switch current.kind {
        case .idea:
            p.tasks = edited.tasks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            var spawn: [SpawnRequest] = []
            for var r in edited.spawn {
                r.title = r.title.trimmingCharacters(in: .whitespacesAndNewlines)
                r.prompt = r.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if r.title.isEmpty && r.prompt.isEmpty { continue }   // a row the user cleared
                guard !r.title.isEmpty, !r.prompt.isEmpty else { return .failure(.incompleteAgent) }
                spawn.append(r)
            }
            p.spawn = spawn
        case .instructionEdit:
            let diff = edited.diff ?? ""
            guard !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.emptyDiff) }
            p.diff = diff
        case .ship, .notice:
            break
        }
        return .success(p)
    }
}

enum ProposalEditError: Error, Equatable, CustomStringConvertible {
    case notFound, notOpen, emptyTitle, incompleteAgent, emptyDiff
    var description: String {
        switch self {
        case .notFound: "No such proposal."
        case .notOpen: "This proposal was already approved or dismissed."
        case .emptyTitle: "A proposal needs a title."
        case .incompleteAgent: "Each agent to start needs a title and a first prompt."
        case .emptyDiff: "The edit is empty. Dismiss the proposal instead."
        }
    }
}

extension Daemon {
    /// Replaces an open proposal with the user's edit and tells every client. Runs on the daemon queue.
    func editProposal(_ c: Connection, _ rid: String, _ edited: Proposal) {
        guard let current = coord.store.proposals[edited.id] else { reply(c, rid, false, ProposalEditError.notFound.description); return }
        if let problem = Self.instructionEditOriginProblem(current, projectRoot: projects[current.projectID]?.rootPath,
                                                           origin: InstructionWrite.Origin(c.kind)) {
            reply(c, rid, false, problem); return
        }
        switch ProposalEdit.apply(edited, to: current) {
        case .failure(let e): reply(c, rid, false, e.description)
        case .success(let p):
            upsertProposal(p)
            reply(c, rid, true)
        }
    }
}
