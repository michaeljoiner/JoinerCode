import Foundation

// Harness update center: update state on `HarnessInfo` and release notes fetched on request
// (`Command.harnessReleaseNotes`). Additive: older daemons send none of this.

public enum HarnessUpdateState: String, Codable, Sendable {
    /// Waiting for the agents running this harness to finish what they are doing.
    case queued
    case updating
    /// The last attempt failed; `HarnessInfo.updateNote` says why. Auto-update skips that version.
    case failed

    /// A state this build doesn't know decodes as `.queued`, so a newer daemon never breaks the list.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = HarnessUpdateState(rawValue: raw) ?? .queued
    }
}

public struct HarnessReleaseNote: Codable, Sendable, Hashable, Identifiable {
    public var version: String
    /// Release title when it says more than the version.
    public var title: String?
    public var publishedAt: Date?
    /// Markdown (GitHub releases, CHANGELOG.md) or plain text (`agy changelog`).
    public var body: String
    public var url: String?

    public var id: String { version }

    public init(version: String, title: String? = nil, publishedAt: Date? = nil, body: String, url: String? = nil) {
        self.version = version; self.title = title; self.publishedAt = publishedAt; self.body = body; self.url = url
    }
}

/// Reply payload of `.harnessReleaseNotes`. `notes` is newest first: the versions after the installed
/// one, or the latest few when the harness is up to date.
public struct HarnessReleaseNotes: Codable, Sendable, Hashable {
    public var harnessID: HarnessID
    /// Where they came from, for the UI ("GitHub releases", "CHANGELOG.md", "agy changelog").
    public var source: String
    /// A page with the full history, when there is one.
    public var sourceURL: String?
    public var fetchedAt: Date
    public var notes: [HarnessReleaseNote]

    public init(harnessID: HarnessID, source: String, sourceURL: String? = nil, fetchedAt: Date = .now,
                notes: [HarnessReleaseNote]) {
        self.harnessID = harnessID; self.source = source; self.sourceURL = sourceURL
        self.fetchedAt = fetchedAt; self.notes = notes
    }
}
