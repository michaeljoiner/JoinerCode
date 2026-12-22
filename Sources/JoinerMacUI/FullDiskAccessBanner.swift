import SwiftUI
import AppKit
import JoinerProtocol

/// Full Disk Access for joinerd, asked once. Agents run under joinerd, so without it macOS stops an agent
/// with a question the first time it touches Desktop, Documents, Downloads or another app's data.
enum FullDiskAccess {
    static let dismissedKey = "fullDiskAccessDismissed"

    /// Opens the Full Disk Access pane and shows joinerd's helper app in Finder, to drag into the list.
    static func open(_ access: DaemonAccess?) {
        if let url = URL(string: DaemonAccess.fullDiskAccessURL) { NSWorkspace.shared.open(url) }
        if let path = access?.grantPath, FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    static let steps = "Drag \(DaemonAccess.displayName) from the Finder window into the Full Disk Access list (or click +, press Cmd-Shift-G and paste its path), turn it on, then restart the background service."
}
