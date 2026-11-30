import Foundation

/// Reply to `Command.uploadAttachment`: where the Mac saved the file.
public struct AttachmentUpload: Codable, Sendable, Hashable {
    /// Largest file a device may send, in bytes (before base64).
    public static let maxBytes = 12 << 20
    public var path: String
    public init(path: String) { self.path = path }
}

#if os(macOS)
/// Where pasted and attached pictures go so an agent can open them: the terminal's ⌘V, the Reader's
/// message box, drops. Claude Code and Antigravity are launched with `--add-dir` for it, so a
/// setting like `blockReadsOutsideWorkingDirectories` still lets them read what was pasted.
public enum AttachmentFolder {
    public static var url: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support/JoinerCode/attachments")
    }
}
#endif
