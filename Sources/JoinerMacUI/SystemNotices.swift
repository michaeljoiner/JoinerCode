import SwiftUI
import AppKit
import JoinerProtocol
import JoinerCore

/// Something about this Mac or a build computer worth fixing. No agent is stopped by it, so it stays out of
/// the Inbox: one line at the bottom of the sidebar, with the details a click away.
enum SystemNotice: Identifiable, Equatable {
    case localNetworkBlocked
    case fullDiskAccess
    case hostDiskLow(name: String, freeGB: Int)

    var id: String {
        switch self {
        case .localNetworkBlocked: "localNetwork"
        case .fullDiskAccess: "fullDiskAccess"
        case .hostDiskLow(let name, _): "disk:" + name
        }
    }

    var line: String {
        switch self {
        case .localNetworkBlocked: "Local network is blocked"
        case .fullDiskAccess: "macOS may interrupt agents"
        case .hostDiskLow(let name, let gb): "\(name) is low on disk, \(gb) GB free"
        }
    }

    var detail: String {
        switch self {
        case .localNetworkBlocked:
            "Agents can't reach phones or other devices on your Wi-Fi. Allow JoinerCode under Local Network, then restart the background service."
        case .fullDiskAccess:
            "Give \(DaemonAccess.displayName) Full Disk Access once, and macOS stops asking each time an agent opens Desktop, Documents, Downloads or another app's files."
        case .hostDiskLow(let name, _):
            "Builds are skipped on \(name) below 5 GB. JoinerCode clears old build products there by itself; what's left needs a look. Clean up on the Builds page also deletes the project copies."
        }
    }

    var isProblem: Bool { self != .fullDiskAccess }

    /// Most pressing first.
    static func current(localNetworkBlocked: Bool, fullDiskAccessMissing: Bool, hosts: [BuildHostState]) -> [SystemNotice] {
        var out: [SystemNotice] = []
        if localNetworkBlocked { out.append(.localNetworkBlocked) }
        for h in hosts where h.host.enabled {
            guard let health = h.health, health.reachable, let free = health.freeDiskBytes, free < 5 * 1_073_741_824 else { continue }
            out.append(.hostDiskLow(name: h.host.name, freeGB: Int(free / 1_073_741_824)))
        }
        if fullDiskAccessMissing { out.append(.fullDiskAccess) }
        return out
    }
}

/// The line itself; an icon when the sidebar is folded to its rail.
struct SystemNoticeLine: View {
    @Environment(AppModel.self) private var model
    @AppStorage(FullDiskAccess.dismissedKey) private var diskAccessDismissed = false
    @AppStorage(Onboarding.doneKey) private var onboarded = false
    var iconOnly = false
    @State private var open = false
    @State private var confirmRestart = false

    private var notices: [SystemNotice] {
        let access = model.store.daemonAccess
        return SystemNotice.current(
            localNetworkBlocked: model.store.localNetwork?.blocked == true,
            fullDiskAccessMissing: access?.fullDiskAccess == false && !diskAccessDismissed && onboarded && !model.isDemo,
            hosts: model.store.buildHosts)
    }

    var body: some View {
        let list = notices
        if let first = list.first {
            Button { open.toggle() } label: {
                HStack(spacing: JC.z(7)) {
                    Image(systemName: first.isProblem ? "exclamationmark.circle" : "info.circle")
                        .foregroundStyle(first.isProblem ? QI.attentionText : QI.textMuted)
                    if !iconOnly {
                        Text(first.line).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                        if list.count > 1 { Text("+\(list.count - 1)").monospacedDigit() }
                    }
                }
                .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                .padding(.horizontal, JC.z(6)).frame(minWidth: JC.z(22), minHeight: JC.z(26)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(first.line)
            .accessibilityLabel(first.line + (list.count > 1 ? " and \(list.count - 1) more" : ""))
            .popover(isPresented: $open, arrowEdge: .trailing) {
                VStack(alignment: .leading, spacing: JC.z(16)) { ForEach(list) { details($0) } }
                    .padding(JC.z(16)).frame(width: JC.z(340), alignment: .leading)
            }
            .confirmationDialog("Restart the background service?", isPresented: $confirmRestart, titleVisibility: .visible) {
                Button("Restart", role: .destructive) { LocalNetworkBanner.restartService() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Claude, Pi and shell agents keep running; the others stop and are resumed in a few seconds. An agent that was already running may need its own restart to pick up a new macOS permission.")
            }
        }
    }

    private func details(_ n: SystemNotice) -> some View {
        VStack(alignment: .leading, spacing: JC.z(6)) {
            Text(n.line).font(QI.Typo.rowStrong).foregroundStyle(QI.text)
            Text(n.detail).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: JC.z(8)) {
                switch n {
                case .localNetworkBlocked:
                    button("Open Settings") { if let u = URL(string: LocalNetworkStatus.settingsURL) { NSWorkspace.shared.open(u) } }
                    button("Restart service") { open = false; confirmRestart = true }
                case .fullDiskAccess:
                    button("Open Full Disk Access") { FullDiskAccess.open(model.store.daemonAccess) }.help(FullDiskAccess.steps)
                    button("Restart service") { open = false; confirmRestart = true }
                    button("Not now", look: .plain) { diskAccessDismissed = true }
                case .hostDiskLow:
                    button("Open Builds") { open = false; model.select(.builds) }
                }
            }
            .padding(.top, JC.z(2))
        }
    }

    private func button(_ title: String, look: NeedCardButtonStyle.Look = .quiet, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(NeedCardButtonStyle(look: look))
    }
}
