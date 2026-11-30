import SwiftUI
import AppKit
import JoinerProtocol

/// Shown when the daemon reports that macOS blocks its local network access. Agents then fail to reach
/// phones and other LAN hosts with "No route to host" although the devices are fine.
struct LocalNetworkBanner: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRestart = false

    static func restartService() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "-k", "gui/\(getuid())/\(LoginItems.label)"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    var body: some View {
        if model.store.localNetwork?.blocked == true {
            JCNotice(icon: "network.slash", tint: JC.amber,
                     title: Text("macOS is blocking local network access for JoinerCode"),
                     detail: "Agents can't reach phones or other devices on your Wi-Fi. Allow JoinerCode under Local Network, then restart the background service.") {
                Button("Open Settings") {
                    if let url = URL(string: LocalNetworkStatus.settingsURL) { NSWorkspace.shared.open(url) }
                }
                .settingsButton()
                .help("Open Local Network settings")
                Button("Restart service") { confirmRestart = true }.settingsButton()
                    .help("Restart the background service")
            }
            .frame(maxWidth: JC.Width.reading)
            .padding(JC.Space.l)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .confirmationDialog("Restart the background service?", isPresented: $confirmRestart, titleVisibility: .visible) {
                Button("Restart", role: .destructive) { Self.restartService() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Running agents stop and are resumed when the service is back, usually within a few seconds.")
            }
        }
    }
}
