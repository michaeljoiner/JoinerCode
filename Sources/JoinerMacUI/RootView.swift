import SwiftUI
import AppKit
import JoinerProtocol

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Bindable private var crashes = CrashReportMonitor.shared
    @AppStorage(SidebarPrefs.hiddenKey) private var sidebarHidden = false
    /// The window's width, which caps the sidebar so the main pane keeps its minimum.
    @State private var windowWidth: CGFloat = 0

    var body: some View {
        let minWidth = PaneLayout.windowMinWidth(scale: UIScale.shared.factor)
        let backdrop = columnBackdrop
        ZStack {
            if model.popDeviceArg != nil { PopDeviceOpener() }
            HStack(spacing: 0) {
                if !sidebarHidden {
                    SidebarView(windowWidth: windowWidth).transition(.move(edge: .leading))
                }
                VStack(spacing: 0) {
                    // With the sidebar hidden, a strip keeps the traffic lights clear of the page and
                    // holds the toggle beside them.
                    if sidebarHidden {
                        HStack(spacing: 0) {
                            Color.clear.frame(width: 78)
                            SidebarToggleButton()
                            ComputerMenu().padding(.leading, 6)
                            Spacer(minLength: 0)
                        }
                        .frame(height: 38)
                        .background { if let backdrop { backdrop } }
                    }
                    mainPane(backdrop)
                }
                // Takes the width left beside the sidebar, never its content's, so nothing in the main
                // pane can push the sidebar (or the window) sideways.
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
            .animation(.smooth(duration: 0.22), value: sidebarHidden)
            if model.showLauncher {
                NewAgentLauncher().transition(.opacity)
            }
            if model.showPalette {
                CommandPalette().transition(.opacity)
            }
            if let sid = model.sideChatSession, model.store.session(sid) != nil {
                SideChat(sessionID: sid).id(sid)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(26)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            // A picture opened from the Images panel, over the whole window.
            ImageViewerHost()
            OnboardingHost()
            LocalNetworkBanner()
            FullDiskAccessBanner()
            ZoomHUD()
        }
        .sheet(isPresented: $crashes.isPresented) { CrashReportSheet(monitor: crashes) }
        .task { if !model.isDemo { crashes.checkOnce() } }
        .glassSurface(.window, in: Rectangle())
        .background(StoreWatchers())
        // Closing the palette or the launcher hands the keyboard back to the terminal on screen.
        .onChange(of: model.showPalette) { _, open in if !open { TerminalPool.shared.requestFocus() } }
        .onChange(of: model.showLauncher) { _, open in if !open { TerminalPool.shared.requestFocus() } }
        .background(WindowConfigurator(minWidth: minWidth))
        .frame(minWidth: minWidth, minHeight: 640)
        .preferredColorScheme(.dark)
        .foregroundStyle(Color.primary)
        .ignoresSafeArea()
    }

    /// The terminal style's color when an agent's column is on screen (`TerminalBackdrop`).
    private var columnBackdrop: Color? {
        let page: ProjectPage? = if case .project(let id) = model.selection { model.pages[id] } else { nil }
        guard TerminalBackdrop.showsColumn(model.selection, page: page) else { return nil }
        return TerminalBackdrop.current
    }

    @ViewBuilder
    private func mainPane(_ backdrop: Color?) -> some View {
        Group {
            switch model.selection {
            case .overview: OverviewView()
            case .usage: UsageView()
            case .builds: BuildQueueView()
            case .project(let id):
                if let p = model.store.project(id) { ProjectView(project: p).id(id) } else { OverviewView() }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        // Over the pane's shade, so OLED's black stays true black.
        .background { if let backdrop { backdrop } }
        .glassSurface(.content, in: Rectangle())
        // Over the content rather than above it, so the page doesn't shift when it comes and goes.
        .overlay(alignment: .top) { ConnectionBanner() }
    }
}

/// Store-driven housekeeping, in its own view so that only this empty view re-runs when the session
/// or project list changes, not the whole window.
private struct StoreWatchers: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: model.store.sessions.filter { $0.updateWaiting == true }.map(\.runKey)) { _, _ in
                model.autoRestartForUpdatesIfNeeded()
            }
            .onChange(of: model.store.projects.filter { $0.kind == .other }.map(\.id), initial: true) { _, _ in
                model.redetectProjectKinds()
            }
            .onChange(of: model.connection.isConnected, initial: true) { _, up in model.connectionChanged(up) }
            .onChange(of: model.store.projects.map { "\($0.id) \($0.sortIndex ?? -1)" }) { _, _ in
                model.syncProjectOrder()
            }
            // Frees kept terminals of sessions that ended, restarted or went away.
            .onChange(of: Runs(model.store.sessions), initial: true) { _, runs in
                guard !model.isDemo else { return }
                TerminalPool.shared.runsChanged(live: runs.live, all: runs.all)
            }
            .accessibilityHidden(true)
    }

    private struct Runs: Equatable {
        var live: Set<String> = []
        var all: Set<String> = []
        init(_ sessions: [Session]) {
            for s in sessions {
                all.insert(s.runKey)
                if s.state != .exited { live.insert(s.runKey) }
            }
        }
    }
}

/// Makes the hosting NSWindow translucent with the content running under the title bar.
struct WindowConfigurator: NSViewRepresentable {
    /// See `PaneLayout.windowMinWidth`.
    var minWidth: CGFloat = 1000

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let width = minWidth
        DispatchQueue.main.async { Self.configure(v.window, minWidth: width) }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        let width = minWidth
        DispatchQueue.main.async { Self.configure(nsView.window, minWidth: width) }
    }

    @MainActor
    static func configure(_ w: NSWindow?, minWidth: CGFloat) {
        guard let w else { return }
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.styleMask.insert(.fullSizeContentView)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.isMovableByWindowBackground = true
        w.minSize = NSSize(width: minWidth, height: 640)
    }
}

/// Opens the device named by `--pop-device=<udid>` in its own window once it's listed (scripted checks).
private struct PopDeviceOpener: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: model.bootedDevices, initial: true) {
                guard let udid = model.popDeviceArg, model.bootedDevices.contains(where: { $0.id == udid }),
                      case .project(let pid) = model.selection else { return }
                model.popDeviceArg = nil
                openWindow(id: DeviceWindowKey.windowID, value: DeviceWindowKey(udid: udid, projectID: pid))
            }
    }
}

/// The size after ⌘+, ⌘− or ⌘0, shown for a moment over the middle of the window (like Preview's).
/// It reads only the change count and the percent, so nothing else redraws for it, and it sleeps
/// once per press: nothing runs while idle.
struct ZoomHUD: View {
    private var scale: UIScale { .shared }
    @State private var visible = false
    /// Which press is on screen; a new press restarts the wait.
    @State private var press = 0

    var body: some View {
        ZStack {
            if visible {
                Text(scale.percent)
                    .font(JC.ui(JC.Size.numeral, weight: .semibold)).monospacedDigit()
                    .padding(.horizontal, JC.Space.xl).padding(.vertical, JC.Space.m)
                    .glassSurface(.overlay, cornerRadius: JC.Radius.card)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    .accessibilityLabel("Zoom \(scale.percent)")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .onChange(of: scale.changes) { _, n in
            press = n
            if !visible { withAnimation(.easeOut(duration: 0.12)) { visible = true } }
        }
        .task(id: press) {
            guard visible else { return }
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.25)) { visible = false }
        }
    }
}
