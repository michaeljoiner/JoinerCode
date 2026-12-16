import Foundation

/// A page an agent saved with `page_save`: a self-contained copy the daemon keeps, so any device can open
/// it after the agent, its worktree or the original file is gone. List with `Command.listPages`, open with
/// `Command.readPage` (reply: `FilePreview`).
public struct SavedPage: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    /// The file it was saved from, on the computer. Saving the same file again updates this page.
    public var path: String
    public var kind: FilePreview.Kind
    /// Bytes of the saved copy, pictures included.
    public var size: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var projectID: ProjectID?
    /// Names as they were when it was saved, so the list reads right after either is removed.
    public var projectName: String?
    public var agentTitle: String?

    public init(id: String, title: String, path: String, kind: FilePreview.Kind, size: Int, createdAt: Date = .now,
                updatedAt: Date = .now, projectID: ProjectID? = nil, projectName: String? = nil, agentTitle: String? = nil) {
        self.id = id; self.title = title; self.path = path; self.kind = kind; self.size = size
        self.createdAt = createdAt; self.updatedAt = updatedAt
        self.projectID = projectID; self.projectName = projectName; self.agentTitle = agentTitle
    }
}
