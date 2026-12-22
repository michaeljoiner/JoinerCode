import Foundation

// Links in an agent's terminal and replies, opened from any device. The computer works out what a click
// or tap points at (`Command.resolveLink`): it has the files, and the conversation, which holds targets
// the screen doesn't show (Codex prints only a file link's title). What the link leads to then loads from
// the computer as it's needed (`Command.readLinked`), so a page with 80 MB of pictures opens on a phone.

/// Where a click or tap landed.
public struct LinkTap: Codable, Sendable, Hashable {
    /// Screen rows around the click, top to bottom, as the terminal shows them.
    public var rows: [String]
    /// The clicked one, as an index into `rows`.
    public var row: Int
    /// The clicked character, as a UTF-16 offset into that row.
    public var offset: Int
    /// The address, when the client already has it: a terminal hyperlink (OSC 8) or a Markdown link.
    /// `rows` may be empty then.
    public var address: String?

    public init(rows: [String], row: Int, offset: Int, address: String? = nil) {
        self.rows = rows; self.row = row; self.offset = offset; self.address = address
    }

    /// A link whose address is known.
    public init(address: String) { self.init(rows: [], row: 0, offset: 0, address: address) }

    /// Rows worth sending on each side of the clicked one.
    public static let context = 12
}

/// What a link opens.
public struct LinkTarget: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// A web or mail address any device can open itself: `url`.
        case web
        /// A page served on the computer itself (`http://localhost:3000`): `url`. Other devices load it
        /// with `Command.readLinked`.
        case local
        /// `path`, with `line` and `column` when the link names them.
        case file
        case folder
        /// A path that isn't there (any more): `path`.
        case missing
    }
    public var kind: Kind
    public var url: String?
    /// Absolute, on the computer.
    public var path: String?
    public var line: Int?
    public var column: Int?
    /// The link's own text, when it has one.
    public var title: String?
    /// For a file: how a preview shows it.
    public var preview: FilePreview.Kind?

    public init(kind: Kind, url: String? = nil, path: String? = nil, line: Int? = nil, column: Int? = nil,
                title: String? = nil, preview: FilePreview.Kind? = nil) {
        self.kind = kind; self.url = url; self.path = path; self.line = line; self.column = column
        self.title = title; self.preview = preview
    }
}

/// One link from an agent's replies (`Command.listLinks`).
public struct AgentLink: Codable, Sendable, Hashable, Identifiable {
    public var id: String { target.url ?? target.path ?? "" }
    public var target: LinkTarget
    /// When the agent last gave it.
    public var at: Date

    public init(target: LinkTarget, at: Date) { self.target = target; self.at = at }
}

/// Reply payload of `Command.listLinkedFolder`.
public struct LinkedFolder: Codable, Sendable, Hashable {
    public struct Entry: Codable, Sendable, Hashable, Identifiable {
        public var id: String { path }
        public var name: String
        public var path: String
        public var isFolder: Bool
        public var size: Int
        public var modified: Date
        public var kind: FilePreview.Kind?

        public init(name: String, path: String, isFolder: Bool, size: Int, modified: Date, kind: FilePreview.Kind? = nil) {
            self.name = name; self.path = path; self.isFolder = isFolder; self.size = size; self.modified = modified; self.kind = kind
        }
    }
    public var path: String
    /// Folders first, then files, each by name.
    public var entries: [Entry]
    /// There were more than came back.
    public var truncated: Bool?

    public init(path: String, entries: [Entry], truncated: Bool? = nil) {
        self.path = path; self.entries = entries; self.truncated = truncated
    }
}

/// Part of a file, or of a page the computer serves to itself.
public struct LinkedRequest: Codable, Sendable, Hashable {
    /// `file:///Users/me/page/index.html`, or `http://localhost:3000/app.js`.
    public var address: String
    /// First byte wanted.
    public var offset: Int
    /// At most this many bytes (the computer caps it at `maxLength`).
    public var length: Int
    /// For a picture file: scaled down so its longer side is at most this, as a JPEG or PNG. Nil: the file as it is.
    public var maxPixels: Int?

    public static let maxLength = 2 << 20

    public init(address: String, offset: Int = 0, length: Int = LinkedRequest.maxLength, maxPixels: Int? = nil) {
        self.address = address; self.offset = offset; self.length = length; self.maxPixels = maxPixels
    }

    /// An address on the computer's own loopback interface.
    public static func isLocal(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1" || host == "0.0.0.0"
    }
}

/// Reply payload of `Command.readLinked`.
public struct LinkedData: Codable, Sendable, Hashable {
    /// The HTTP status: 200 for a file, 404 when it isn't there, a local server's own answer otherwise.
    public var status: Int
    /// With the charset when there is one.
    public var mediaType: String
    /// base64
    public var data: String
    public var offset: Int
    /// Bytes in the whole thing (after scaling, for a picture).
    public var total: Int
    /// Where the address ended up after the local server's redirects, when that's elsewhere.
    public var location: String?

    public init(status: Int, mediaType: String, data: String, offset: Int, total: Int, location: String? = nil) {
        self.status = status; self.mediaType = mediaType; self.data = data; self.offset = offset; self.total = total; self.location = location
    }
}
