import SwiftUI
import AppKit
import JoinerProtocol

/// A strip at the top of the window while the daemon is unreachable (after a second or two, so a
/// brief drop shows nothing), and for a few seconds after a command fails. Mount it once over the
/// main content; it takes no space while there is nothing to say.
struct ConnectionBanner: View {
    @Environment(AppModel.self) private var model

    init() {}

    var body: some View {
        VStack(spacing: 8) {
            if model.showDisconnected, !model.connection.isConnected {
                if model.remoteLink?.problem?.contains(RemoteLink.localNetworkHint) == true {
                    JCNotice(icon: "network.slash", tint: JC.amber, title: Text(disconnectedText)) {
                        Button("Open Settings") {
                            if let url = URL(string: LocalNetworkStatus.settingsURL) { NSWorkspace.shared.open(url) }
                        }.settingsButton()
                    }
                    .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.surface))
                } else {
                    row(icon: "bolt.horizontal.circle", tint: JC.amber, text: disconnectedText, dismiss: nil)
                }
            }
            if let error = model.transientError {
                row(icon: "exclamationmark.triangle", tint: JC.red, text: error) { model.dismissError() }
            }
        }
        .frame(maxWidth: JC.Width.reading)
        .padding(.horizontal, JC.Space.l).padding(.top, JC.Space.m)
        .frame(maxWidth: .infinity, alignment: .top)
        .animation(.smooth(duration: 0.2), value: model.showDisconnected)
        .animation(.smooth(duration: 0.2), value: model.transientError)
    }

    private var disconnectedText: String {
        if let r = model.remote {
            return (model.remoteLink?.problem ?? "Connecting to \(r.name)...") + " Switch computers from the menu at the top of the sidebar."
        }
        if case .daemonNotRunning = model.connection {
            return "JoinerCode's daemon is not running and could not be started. Retrying."
        }
        return "JoinerCode's daemon is not running. Reconnecting."
    }

    private func row(icon: String, tint: Color, text: String, dismiss: (() -> Void)?) -> some View {
        JCNotice(icon: icon, tint: tint, title: Text(text)) {
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark").font(JC.ui(JC.Size.tiny, weight: .semibold)) }
                    .buttonStyle(QuietButtonStyle()).help("Dismiss").accessibilityLabel("Dismiss")
            }
        }
        // Over the page, so it needs a solid backing under its wash.
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.surface))
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
