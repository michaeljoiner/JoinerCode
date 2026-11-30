import Foundation
import GhosttyTerminal
import JoinerProtocol

/// Pictures and files on the terminal. Ghostty's view already pastes a dropped or copied file as its
/// path and writes a pasted or dropped picture to a file first; Claude Code then attaches an image
/// path it sees in a paste ([Image #n]). This points that staging at a folder the agents can read.
public enum TerminalPaste {
    /// Points staging at `AttachmentFolder`, which the agents can read. Call once at launch.
    @MainActor
    public static func useAttachmentFolder() {
        TerminalFileStaging.directory = AttachmentFolder.url
    }

    /// A path escaped the way a file dropped on a terminal is, so a program reads it as one path.
    public static func escaped(_ path: String) -> String {
        var out = ""
        for ch in path {
            if " ()[]{}<>\"'`!#$&;|*?\\\t~".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }
}
