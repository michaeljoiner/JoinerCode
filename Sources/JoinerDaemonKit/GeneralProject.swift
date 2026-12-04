import Foundation
import JoinerProtocol

// The General project (`Project.generalID`): one-off agents that belong to no code project. Made on the
// first new agent that names it, in a folder of its own under home. Claude doesn't keep trust for the
// home folder itself, so starting there would ask on every launch; this folder is trusted once, by us.

extension Daemon {
    static var generalFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: Project.generalFolderName, directoryHint: .isDirectory)
    }

    /// The General project, made (with its folder) when missing. Nil when the folder can't be made.
    @discardableResult
    func ensureGeneralProject() -> Project? {
        let folder = Self.generalFolder
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { log("General project: can't make \(folder.path): \(error.localizedDescription)"); return nil }
        if let p = projects[Project.generalID] { return p }
        let p = Project(id: Project.generalID, name: Project.generalName, kind: .other, rootPath: folder.path, colorHex: "#8E8E93")
        projects[p.id] = p
        broadcast(.projectUpserted(p))
        markDirty()
        return p
    }

    /// What a new General agent may not have: a coordinator, a worktree. Returns the refusal, if any.
    func adjustGeneralRequest(_ req: inout NewSessionRequest) -> String? {
        guard req.projectID == Project.generalID else { return nil }
        if req.role == .coordinator { return "One-off agents have no coordinator. Start a coordinator in a project." }
        req.useWorktree = false
        return ensureGeneralProject() == nil ? "Couldn't make the ~/\(Project.generalFolderName) folder." : nil
    }

    /// Trusts the General folder in the account's Claude config before Claude starts there.
    func pretrustGeneral(_ session: Session) {
        guard session.harnessID == "claude", session.projectID == Project.generalID else { return }
        if let problem = Self.addClaudeTrust(paths: Self.trustPaths(for: session.cwd), configFile: claudeConfigFile(session)) {
            log("session \(session.id): couldn't pre-trust the General folder: \(problem)")
        }
    }
}
