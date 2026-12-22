import Foundation

// Showcase: what agents made for the owner to look at (plans, previews, reports, screenshots), kept by the
// daemon and shown the same on every client. The wire and the tools call one item a "page".

/// A page an agent saved with `page_save`: a self-contained copy the daemon keeps, so any device can open
/// it after the agent, its worktree or the original file is gone. List with `Command.listPages`, open with
/// `Command.readPage` (reply: `FilePreview`).
public struct SavedPage: Codable, Sendable, Hashable, Identifiable {
    /// What the list calls this, everywhere.
    public static let collection = "Showcase"

    /// An earlier or current save of a page.
    public struct Version: Codable, Sendable, Hashable, Identifiable {
        public var id: Int { number }
        public var number: Int
        public var at: Date
        public var size: Int
        public init(number: Int, at: Date, size: Int) { self.number = number; self.at = at; self.size = size }
    }

    public var id: String
    public var title: String
    /// The file it was saved from, on the computer. Saving the same file again updates this page. A page
    /// made from text or pictures has a made-up name with no folder.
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
    /// What it is: one of `types`. A client shows one it doesn't know as a plain page. Nil from older daemons.
    public var type: String?
    /// One line about it, from the agent.
    public var summary: String?
    /// Rises by one each time the content changes. Nil from older daemons.
    public var version: Int?
    /// Every version still kept, newest first, the current one included. Nil when there is only one.
    public var versions: [Version]?
    /// The agent that saved it last.
    public var sessionID: SessionID?

    public static let types = ["plan", "overview", "preview", "screenshots", "report"]

    public init(id: String, title: String, path: String, kind: FilePreview.Kind, size: Int, createdAt: Date = .now,
                updatedAt: Date = .now, projectID: ProjectID? = nil, projectName: String? = nil, agentTitle: String? = nil,
                type: String? = nil, summary: String? = nil, version: Int? = nil, versions: [Version]? = nil, sessionID: SessionID? = nil) {
        self.id = id; self.title = title; self.path = path; self.kind = kind; self.size = size
        self.createdAt = createdAt; self.updatedAt = updatedAt
        self.projectID = projectID; self.projectName = projectName; self.agentTitle = agentTitle
        self.type = type; self.summary = summary; self.version = version; self.versions = versions; self.sessionID = sessionID
    }

    /// "Plan", "Screenshots". Nil when the page says nothing a client knows.
    public var typeName: String? { type.flatMap { Self.types.contains($0) ? $0.capitalized : nil } }

    /// SF Symbol for its type.
    public var symbol: String {
        switch type {
        case "plan": "checklist"
        case "overview": "rectangle.3.group"
        case "preview": "macwindow"
        case "screenshots": "photo.on.rectangle.angled"
        case "report": "chart.bar.doc.horizontal"
        default: "doc.richtext"
        }
    }

    // MARK: Links

    /// `joiner-page://<id>` in an agent's reply opens the page on any client.
    public static let linkScheme = "joiner-page"
    public var link: String { Self.linkScheme + "://" + id }

    /// The page a link names. Ids are letters, digits and hyphens; anything else is not one.
    public static func id(fromLink link: String) -> String? {
        let prefix = linkScheme + "://"
        guard link.lowercased().hasPrefix(prefix) else { return nil }
        let id = link.dropFirst(prefix.count).prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !id.isEmpty, id.count <= 64, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return String(id)
    }
}
