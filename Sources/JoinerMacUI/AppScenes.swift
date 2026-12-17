import SwiftUI
import JoinerProtocol

/// All scenes of the app. `App/JoinerCodeApp.swift` returns this from its `body`.
public struct JoinerCodeScenes: Scene {
    private let model: AppModel
    public init() {
        // Before the first window: scroll bars show only while scrolling.
        OverlayScrollers.install()
        model = AppModel.shared
    }

    public var body: some Scene {
        WindowGroup("JoinerCode", id: "main") {
            RootView().environment(model).background(DemoSettingsOpener(enabled: model.isDemo))
                .background(MainWindowTracker(model: model))
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1384, height: 844)
        .commands { AppCommands(model: model) }

        WindowGroup("Device", id: DeviceWindowKey.windowID, for: DeviceWindowKey.self) { $key in
            DeviceWindow(key: key).environment(model)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 440, height: 900)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView().environment(model).preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)

        MenuBarExtra {
            MenuBarContent().environment(model)
        } label: {
            MenuBarLabel().environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New agent…") { model.openLauncher() }.keyboardShortcut("n")
            Button("New one-off agent…") { model.openLauncher(project: Project.generalID) }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Add project…") { if let p = model.addProjectFromFolder() { model.select(.project(p.id)) } }
                .keyboardShortcut("o")
        }
        CommandGroup(replacing: .sidebar) { SidebarMenuItem() }
        CommandGroup(after: .sidebar) {
            // The agent on screen: Find, Open in Terminal or Back to chat (also in its "..." menu).
            AgentViewMenuItems(model: model)
            Divider()
            // The project's panels and pages (Board, Devices, Browser, Images, Instructions, Past
            // conversations, Store listing, Side by side) for the project on screen.
            HeaderToolMenuItems(model: model)
            Divider()
        }
        CommandGroup(after: .toolbar) {
            ZoomMenuItems(model: model)
            Divider()
        }
        CommandMenu("Go") {
            Button("Inbox") { model.select(.overview) }.keyboardShortcut("1")
            Divider()
            Button("Command palette") { withAnimation(.smooth(duration: 0.15)) { model.showPalette.toggle() } }
                .keyboardShortcut("k")
            Button("Side chat") {
                withAnimation(.smooth(duration: 0.2)) {
                    model.sideChatSession = model.sideChatSession == nil ? model.paletteCurrentSession?.id : nil
                }
            }
            .keyboardShortcut(";")
        }
        // Takes every app back from every agent at once (`cu_stop_all`); each one's card has its own Stop.
        CommandMenu("Control") {
            Button("Stop computer use") {
                let tools = model.tools
                Task { _ = await tools.call("cu_stop_all", [:], timeout: .seconds(10)) }
            }
            .keyboardShortcut(".", modifiers: [.command, .option])
            Divider()
            // AppModel's key monitor takes ⌥⌘V first, so it also works while a terminal has focus.
            Button("Dictate to agent") {
                if let s = model.paletteCurrentSession, s.state != .exited { TerminalDictation.shared.toggle(runKey: s.runKey) }
            }
            .keyboardShortcut("v", modifiers: [.command, .option])
            Divider()
            MuteMenuItem()
        }
    }
}

/// View > Zoom In, Zoom Out, Actual Size, greyed out at the limits. A view of their own so they follow
/// `UIScale`. The keys (⌘+, ⌘=, ⌘⇧=, ⌘−, ⌘0) are caught first by AppModel's monitor, so they also
/// work while a terminal has focus; the shortcuts here are what the menu shows.
private struct ZoomMenuItems: View {
    let model: AppModel
    private var scale: UIScale { .shared }

    var body: some View {
        Button("Zoom in") { model.zoom(.in) }.keyboardShortcut("+").disabled(!scale.canZoomIn)
        Button("Zoom out") { model.zoom(.out) }.keyboardShortcut("-").disabled(!scale.canZoomOut)
        Button("Actual size") { model.zoom(.reset) }.keyboardShortcut("0").disabled(scale.isActualSize)
    }
}

struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: model.attentionCount > 0 ? "bell.badge.fill" : "terminal")
            if model.attentionCount > 0 { Text("\(model.attentionCount)") }
            if SoundMute.shared.isMuted { Image(systemName: "speaker.slash.fill") }
        }
        // The label lives as long as the app, so its opener still works after the main window closed.
        .onAppear {
            let open = openWindow
            model.openMainWindowScene = { open(id: "main") }
        }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = model.store
        let tally = model.tally
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                stat(model.attentionCount, "need you", JC.amber)
                stat(tally.working, "working", JC.blue)
                stat(tally.done, "done", JC.green)
            }
            let attention = model.visibleAttention
            if !attention.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(attention) { a in
                        let s = store.session(a.sessionID)
                        Button {
                            if let s { model.openProject(s.projectID, session: s.id) } else { model.showMainWindow() }
                        } label: {
                            HStack(spacing: 8) {
                                Dot(color: JC.amber)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("\(s.flatMap { store.project($0.projectID)?.name } ?? "") · \(s?.title ?? "")")
                                        .font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                                    Text(a.title).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "arrow.right").font(JC.ui(JC.Size.tiny)).foregroundStyle(JC.secondary)
                            }
                            .padding(8).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .glassSurface(.pill, cornerRadius: JC.Radius.card)
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Mute all sound", isOn: Binding(get: { SoundMute.shared.isMuted }, set: { SoundMute.shared.setMuted($0) }))
                    .toggleStyle(.switch).controlSize(.small).font(JC.ui(JC.Size.bodySmall))
                MuteStatusNote()
            }
            if !store.devices.isEmpty {
                Button("Disconnect all phones…") { confirmDisconnect() }.buttonStyle(.link).font(JC.ui(JC.Size.small))
            }
            HStack {
                Button("Open JoinerCode") { model.showMainWindow() }
                Button("New agent…") { model.openLauncher(); model.showMainWindow() }
                Spacer()
                SettingsLink { Text("Settings…") }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.link).font(JC.ui(JC.Size.small))
        }
        .padding(14).frame(width: 340)
    }

    private func confirmDisconnect() {
        let alert = NSAlert()
        alert.messageText = "Disconnect all phones?"
        alert.informativeText = "Every paired phone is disconnected now and has to be paired again."
        alert.addButton(withTitle: "Disconnect all")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { model.send(.revokeDevice(id: nil)) }
    }

    private func stat(_ n: Int, _ label: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Text("\(n)").font(JC.ui(JC.Size.title, weight: .bold)).foregroundStyle(n > 0 ? color : JC.secondary)
            Text(label).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
        }
    }
}

/// Tells the model which NSWindow is the main one, so "Open" brings it back instead of opening another.
private struct MainWindowTracker: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> TrackerView {
        // A second way to the scene opener, in case the menu bar label hasn't appeared.
        if model.openMainWindowScene == nil {
            let open = context.environment.openWindow
            model.openMainWindowScene = { open(id: "main") }
        }
        return TrackerView(model: model)
    }
    func updateNSView(_ view: TrackerView, context: Context) {}

    final class TrackerView: NSView {
        let model: AppModel
        init(model: AppModel) { self.model = model; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { model.mainWindow = window }
        }
    }
}

/// Demo only (`--demo --demo-screen=settings` or `=add-account`): opens the Settings window after launch, for screenshots.
private struct DemoSettingsOpener: View {
    let enabled: Bool
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear.task {
            let args = CommandLine.arguments
            guard enabled, args.contains("--demo-screen=settings") || args.contains("--demo-screen=add-account") else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            openSettings()
        }
    }
}

/// View > Show Reader (⇧⌘R), Find (⌘F), Open in Terminal and Back to chat, for the agent on screen. Find
/// is listed only while the Reader shows, so ⌘F still reaches a terminal's own find everywhere else.
struct AgentViewMenuItems: View {
    let model: AppModel

    var body: some View {
        Group {
            if let s = model.paletteCurrentSession {
                let items = AgentMenuItem.items(AgentMenuItem.Facts(session: s, model: model))
                if AppModel.hasReader(s) {
                    Button(model.pane(for: s) == .reader ? "Show Terminal" : "Show Reader") { model.toggleReader(s) }
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                }
                if items.contains(.find) {
                    Button("Find") { model.showReaderFind() }.keyboardShortcut("f")
                }
                if items.contains(.openInTerminal) {
                    Button("Open in Terminal") { model.openInTerminal(s) }
                }
                if items.contains(.backToChat) {
                    Button("Back to chat") { model.backToChat(s) }
                }
            }
        }
        .environment(model)
    }
}
