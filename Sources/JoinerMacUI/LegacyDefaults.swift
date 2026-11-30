import Foundation

/// Settings left behind by views that are gone, cleaned up once at launch.
///
/// The Mac's Reader (the chat view of an agent) was removed: agents show their terminal, and its
/// settings and caches are dropped. So was the message box under the terminal: the terminal is the
/// one place to type, and the box's setting, its saved drafts and its one-time reset flag go too.
enum LegacyDefaults {
    static let readerByDefault = "readerByDefault"
    /// The Reader's font, detail level, artifact rail, unread marks and Claude command cache.
    static let readerKeys = [readerByDefault, "readerSerif", "readerDetailed", "readerRailShown",
                             "readerLastViewed", "readerClaudeBuiltIns"]
    /// The message box's "keep open" setting, its unsent drafts and its reset flag.
    static let messageBoxKeys = ["showComposer", "composerDrafts", "composerResetToHidden"]

    static func migrate(_ defaults: UserDefaults = .standard) {
        for key in readerKeys + messageBoxKeys where defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
    }
}
