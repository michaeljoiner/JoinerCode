import SwiftUI
import AppKit
import JoinerProtocol

/// Full Disk Access for joinerd, asked once. Agents run under joinerd, so without it macOS stops an agent
/// with a question the first time it touches Desktop, Documents, Downloads or another app's data.
enum FullDiskAccess {
    static let dismissedKey = "fullDiskAccessDismissed"

    /// Opens the Full Disk Access pane and shows joinerd in Finder, to drag into the list.
    static func open(_ access: DaemonAccess?) {
        if let url = URL(string: DaemonAccess.fullDiskAccessURL) { NSWorkspace.shared.open(url) }
        if let path = access?.executablePath, FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    static let steps = "Drag joinerd from the Finder window into the Full Disk Access list (or click +, press Cmd-Shift-G and paste its path), turn it on, then restart the background service."
}

/// Shown once on launch while joinerd lacks Full Disk Access, until it's granted or dismissed.
struct FullDiskAccessBanner: View {
    @Environment(AppModel.self) private var model
    @AppStorage(FullDiskAccess.dismissedKey) private var dismissed = false
    @AppStorage(Onboarding.doneKey) private var onboarded = false
    @State private var confirmRestart = false

    var body: some View {
        let access = model.store.daemonAccess
        if let access, !access.fullDiskAccess, !dismissed, onboarded, !model.isDemo, model.store.localNetwork?.blocked != true {
            JCNotice(icon: "lock.shield", tint: JC.blue,
                     title: Text("Let agents work without macOS questions"),
                     detail: "Give joinerd Full Disk Access once, and macOS stops asking each time an agent opens Desktop, Documents, Downloads or another app's files.") {
                Button("Open Full Disk Access") { FullDiskAccess.open(access) }.settingsButton().help(FullDiskAccess.steps)
                Button("Restart service") { confirmRestart = true }.settingsButton()
                    .help("Restart the background service")
                Button("Not now") { dismissed = true }.buttonStyle(RectButtonStyle(kind: .quiet, height: 28))
            }
            .frame(maxWidth: JC.Width.reading)
            .padding(JC.Space.l)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .confirmationDialog("Restart the background service?", isPresented: $confirmRestart, titleVisibility: .visible) {
                Button("Restart", role: .destructive) { LocalNetworkBanner.restartService() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Running agents stop and are resumed when the service is back, usually within a few seconds.")
            }
        }
    }
}
