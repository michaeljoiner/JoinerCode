import SwiftUI
import AppKit
import JoinerProtocol

/// First-run walkthrough: harnesses, a first project, the background daemon and login item, phone
/// pairing. Shown once, only to someone with no projects yet, never in demo mode. Every step can be
/// skipped, and "Skip setup" ends it at once.
struct OnboardingHost: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Onboarding.doneKey) private var done = false

    var body: some View {
        let store = model.store
        // The harness list arrives with the daemon's snapshot, so an empty project list is only
        // trusted once it is there. Anyone who already has a project never sees the walkthrough.
        let ready = store.connected && !store.harnesses.isEmpty
        let hasProjects = store.projects.contains { $0.id != AppModel.scratchProjectID }
        Group {
            if !done, !model.isDemo, ready, !hasProjects {
                OnboardingView { done = true }
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.2), value: done)
        .onChange(of: ready && hasProjects) { _, existing in
            if existing, !done { done = true }
        }
        // Held back at launch while onboarding was due (AppModel), so the prompt doesn't cover it.
        .onChange(of: done) { _, now in
            if now { model.notifications.requestAuthorization() }
        }
    }
}

enum Onboarding {
    static let doneKey = "onboardingDone"

    /// How to install a harness that isn't on this Mac. `commands` are copyable shell lines.
    struct InstallHint {
        var commands: [String]
        var link: URL?
        var note: String?
    }

    static func installHint(for id: HarnessID) -> InstallHint? {
        switch id {
        case "claude":
            return InstallHint(commands: ["curl -fsSL https://claude.ai/install.sh | bash",
                                          "npm install -g @anthropic-ai/claude-code"],
                               note: "Either line works. The first needs no Node.")
        case "codex": return InstallHint(commands: ["npm install -g @openai/codex"])
        case "opencode2": return InstallHint(commands: ["npm install -g @opencode-ai/cli"])
        case "pi": return InstallHint(commands: ["npm install -g @mariozechner/pi-coding-agent"])
        case "agy":
            return InstallHint(commands: [], link: URL(string: "https://antigravity.google"),
                               note: "Install Antigravity, then turn on its command line tool.")
        default: return nil
        }
    }
}

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settingsPage") private var settingsPage = "general"
    var onFinish: () -> Void

    enum Step: Int, CaseIterable {
        case harnesses, project, background, access, phone
        var title: String {
            switch self {
            case .harnesses: "Your agents"
            case .project: "Add a project"
            case .background: "Agents keep running"
            case .access: "Fewer questions from macOS"
            case .phone: "Check in from your phone"
            }
        }
    }

    @State private var step: Step = .harnesses
    @State private var checking = false
    @State private var startAtLogin = LoginItems.isEnabled
    @State private var addedProject: Project?
    @State private var copied: String?

    var body: some View {
        ZStack {
            QI.scrim.opacity(0.45).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                header
                ScrollView {
                    content.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 28).padding(.bottom, 8)
                }
                .scrollIndicators(.never)
                .frame(maxHeight: 360)
                footer
            }
            .frame(width: 600)
            .glassSurface(.overlay, cornerRadius: JC.Radius.overlay)
            .shadow(color: QI.scrim.opacity(0.5), radius: 35, y: 24)
        }
        .onExitCommand(perform: onFinish)
    }

    // MARK: Chrome

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.self) { s in
                    Capsule().fill(s.rawValue <= step.rawValue ? JC.blue : QI.text.opacity(0.14))
                        .frame(width: s == step ? 22 : 8, height: 6)
                }
                Spacer()
                Button("Skip setup", action: onFinish)
                    .buttonStyle(.plain).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            }
            Text(step == .harnesses ? "Welcome to JoinerCode" : step.title)
                .font(JC.ui(JC.Size.numeral, weight: .bold)).padding(.top, 6)
            Text(subtitle).font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondaryStrong)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 16)
    }

    private var subtitle: String {
        switch step {
        case .harnesses: "JoinerCode runs the coding agents you already use. Here is what it found on this Mac."
        case .project: "Projects hold your agents, their browser and devices. Pick a folder to start with."
        case .background: "A small background process, joinerd, owns every agent. Closing this window or quitting the app does not stop them."
        case .access: "macOS asks joinerd for permission the first time an agent touches a protected folder. Answer once here instead."
        case .phone: "Pair a phone to see what your agents are doing and answer their questions from anywhere."
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if step != .harnesses {
                Button("Back") { go(-1) }.buttonStyle(RectButtonStyle(kind: .plain))
            }
            Spacer()
            if step != .phone, !stepComplete {
                Button("Skip this step") { go(1) }.buttonStyle(RectButtonStyle(kind: .outline))
            }
            Button(step == .phone ? "Done" : "Continue") { step == .phone ? onFinish() : go(1) }
                .buttonStyle(RectButtonStyle(kind: .primary))
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 28).padding(.vertical, 18)
    }

    private var stepComplete: Bool {
        switch step {
        case .harnesses: !installed.isEmpty
        case .project: addedProject != nil
        case .background, .phone: true
        case .access: model.store.daemonAccess?.fullDiskAccess != false
        }
    }

    private func go(_ delta: Int) {
        guard let next = Step(rawValue: step.rawValue + delta) else { return }
        withAnimation(.smooth(duration: 0.2)) { step = next }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .harnesses: harnessStep
        case .project: projectStep
        case .background: backgroundStep
        case .access: accessStep
        case .phone: phoneStep
        }
    }

    // MARK: Harnesses

    private var listed: [HarnessInfo] { model.store.harnesses.filter { $0.id != "generic" } }
    private var installed: [HarnessInfo] { listed.filter(\.installed) }
    private var missing: [HarnessInfo] { listed.filter { !$0.installed } }

    private var harnessStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            if installed.isEmpty {
                Text("No agents found yet. Install one below, then check again.")
                    .font(JC.ui(JC.Size.body)).foregroundStyle(JC.amberText)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    SectionLabel("Installed")
                    ForEach(installed) { h in
                        HStack(spacing: 10) {
                            HarnessLogo(harnessID: h.id, glyph: h.glyph, size: 16).frame(width: 20)
                            Text(h.displayName).font(JC.ui(JC.Size.body, weight: .medium))
                            if let v = h.installedVersion { Text(v).font(JC.mono(JC.Size.caption)).foregroundStyle(JC.secondary) }
                            Spacer()
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(JC.green)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            if !missing.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionLabel("Not installed")
                    ForEach(missing) { h in missingRow(h) }
                }
            }
            HStack(spacing: 10) {
                Button(checking ? "Checking" : "Check again") { checkAgain() }
                    .buttonStyle(RectButtonStyle(kind: .plain, height: 28, radius: JC.Radius.row))
                    .disabled(checking)
                Text("Run an install command in Terminal, then check again.")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
        }
    }

    private func missingRow(_ h: HarnessInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                HarnessLogo(harnessID: h.id, glyph: h.glyph, size: 16).frame(width: 20).opacity(0.7)
                Text(h.displayName).font(JC.ui(JC.Size.body, weight: .medium)).foregroundStyle(JC.secondaryStrong)
            }
            if let hint = Onboarding.installHint(for: h.id) {
                ForEach(hint.commands, id: \.self) { commandRow($0) }
                if let note = hint.note { Text(note).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary) }
                if let link = hint.link {
                    Link(link.host() ?? link.absoluteString, destination: link).font(JC.ui(JC.Size.small)).foregroundStyle(JC.blueText)
                }
            } else {
                Text("See its documentation for how to install it.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
        }
        .padding(.leading, 30)
        .padding(.vertical, 2)
    }

    private func commandRow(_ cmd: String) -> some View {
        HStack(spacing: 8) {
            Text(cmd).font(JC.mono(JC.Size.label)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 6)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cmd, forType: .string)
                copied = cmd
            } label: {
                Image(systemName: copied == cmd ? "checkmark" : "doc.on.doc").font(JC.ui(JC.Size.caption))
            }
            .buttonStyle(.plain).foregroundStyle(JC.secondaryStrong)
            .help("Copy")
            .accessibilityLabel("Copy command")
        }
        .padding(.horizontal, 10).frame(height: 28)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
    }

    private func checkAgain() {
        checking = true
        Task {
            _ = try? await model.store.request(.checkHarnessUpdates)
            checking = false
        }
    }

    // MARK: Project

    private var projectStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let p = addedProject {
                HStack(spacing: 12) {
                    ProjectTile(name: p.name, colorHex: p.colorHex, rootPath: p.rootPath)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name).font(JC.ui(JC.Size.large, weight: .semibold))
                        Text(abbreviatedPath(p.rootPath)).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(JC.green)
                }
                .padding(12).glassSurface(.card, cornerRadius: JC.Radius.card)
            }
            Button(addedProject == nil ? "Choose folder…" : "Choose another folder…") {
                if let p = model.addProjectFromFolder() { addedProject = p }
            }
            .buttonStyle(RectButtonStyle(kind: addedProject == nil ? .primary : .plain))
            Text("Use the folder you open in your editor, usually a git repository. You can add more any time with ⌘O.")
                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Background

    private var backgroundStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            bullet("terminal", "Each agent runs in a terminal that joinerd owns. The window is only a view of it.")
            bullet("arrow.clockwise", "If the app quits or updates, your agents carry on, and reopening the app picks them up where they are.")
            bullet("iphone", "Your phone talks to joinerd, so it works even with the window closed.")
            Toggle(isOn: $startAtLogin) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Start at login").font(JC.ui(JC.Size.body, weight: .medium))
                    Text("Starts joinerd and the app when you log in, and restarts joinerd if it crashes.")
                        .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                }
            }
            .toggleStyle(.switch).tint(JC.blue)
            .padding(12).glassSurface(.card, cornerRadius: JC.Radius.card)
            .onChange(of: startAtLogin) { _, on in
                Task.detached(priority: .utility) { LoginItems.apply(enabled: on) }
            }
            Text("You can change this later in Settings, General.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
        }
    }

    private func bullet(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).font(JC.ui(JC.Size.small)).foregroundStyle(JC.blueText).frame(width: 18)
            Text(text).font(JC.ui(JC.Size.body)).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Access

    private var accessStep: some View {
        let access = model.store.daemonAccess
        return VStack(alignment: .leading, spacing: 14) {
            bullet("folder", "Full Disk Access lets agents read and write Desktop, Documents, Downloads and other apps' files without macOS stopping them to ask.")
            bullet("network", "Local Network lets agents reach phones and other devices on your Wi-Fi. macOS asks for it once for \(DaemonAccess.displayName): choose Allow.")
            bullet("key", "If macOS asks whether joinerd (\(DaemonAccess.displayName)) may use a keychain item, choose Always Allow.")
            if access?.fullDiskAccess == true {
                Label("\(DaemonAccess.displayName) has Full Disk Access", systemImage: "checkmark.circle.fill")
                    .font(JC.ui(JC.Size.body, weight: .medium)).foregroundStyle(JC.greenText)
            } else {
                Text(FullDiskAccess.steps).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Open Full Disk Access") { FullDiskAccess.open(access) }.settingsButton()
                    Button("Restart background service") { LocalNetworkBanner.restartService() }.settingsButton()
                }
            }
        }
    }

    // MARK: Phone

    private var phoneStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            bullet("bell.badge", "Get a notification when an agent needs you, and answer it from the lock screen.")
            bullet("lock", "Your phone connects to this Mac over Tailscale. Nothing passes through a server we run.")
            HStack(spacing: 10) {
                Button("Pair a phone…") {
                    settingsPage = "devices"
                    openSettings()
                }
                .buttonStyle(RectButtonStyle(kind: .primary))
                Text("Opens Settings, Devices.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
            Text("Not now is fine. Pairing is always in Settings, Devices.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
        }
    }
}
