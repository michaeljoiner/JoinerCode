import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase

    /// The lock cover: while locked, and whenever the scene isn't active (the app switcher snapshot).
    private var coverShown: Bool {
        model.isPaired && model.lockEnabled && (model.isLocked || phase != .active)
    }

    var body: some View {
        ZStack {
            JC.bg.ignoresSafeArea()
            if model.isPaired { tabs } else { PairingView() }
        }
        .preferredColorScheme(.dark)
        .tint(JC.accent)
        .overlay(alignment: .top) { BannerView() }
        // Covers the first frames, before the cover window exists. The window covers sheets too.
        .overlay { if coverShown { LockView() } }
        .sheet(item: Binding(get: { model.presentedSheet }, set: { if $0 == nil { model.sheetClosed() } })) { sheet in
            sheetContent(sheet)
        }
        .task { if !model.isDemo { Tailnet.shared.start() } }
        .onChange(of: coverShown, initial: true) { _, shown in LockCover.shared.show(shown, model: model) }
        .onChange(of: phase, initial: true) { _, new in
            switch new {
            case .active:
                model.sceneBecameActive()
                if model.isLocked { Task { await model.unlockOnOpen() } }
            case .background: model.sceneEnteredBackground()
            default: break
            }
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: ActiveSheet) -> some View {
        switch sheet {
        case .approval(let c, let id): ApprovalSheet(attentionID: id).environment(model.computer(c))
        case .proposal(let c, let id): ProposalSheet(proposalID: id).environment(model.computer(c))
        case .newAgent(let c): NewAgentView().environment(model.computer(c))
        case .addProject(let c): AddProjectView().environment(model.computer(c))
        case .addComputer: PairingView(adding: true)
        case .signIn(let url):
            TailnetSignInView(url: url)
                .overlay(alignment: .topTrailing) {
                    Button("Not now") { model.dismissSignIn() }
                        .font(.subheadline)
                        .padding(16)
                }
        }
    }

    @ViewBuilder private var tabs: some View {
        @Bindable var model = model
        TabView(selection: $model.selectedTab) {
            Tab("Agents", systemImage: "square.stack.3d.up", value: AppTab.agents) { HomeView() }
            Tab("Inbox", systemImage: "tray", value: AppTab.inbox) { InboxView() }
                .badge(model.inboxTotal)
            Tab(computerTabTitle, systemImage: computerTabSymbol, value: AppTab.mac) { MacStatusView() }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) { SettingsView() }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
    }

    /// One computer: "Mac" (or "PC"), as before. Several: "Computers".
    private var computerTabTitle: String {
        guard model.computers.count == 1, let only = model.computers.first else { return "Computers" }
        return only.kind == .mac ? "Mac" : (only.kind == .windows ? "PC" : "Computer")
    }

    private var computerTabSymbol: String {
        guard model.computers.count == 1, let only = model.computers.first else { return "desktopcomputer" }
        return only.kind.symbol
    }
}

struct BannerView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let text = model.banner {
            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(JC.text)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .padding(.top, 8).padding(.horizontal, 20)
                .transition(.move(edge: .top).combined(with: .opacity))
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

struct LockView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        ZStack {
            JC.bg.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "faceid").font(.system(size: JC.heroIcon, weight: .light)).foregroundStyle(JC.text2)
                Text("JoinerCode is locked").font(.headline).foregroundStyle(JC.text)
                Button("Unlock") { Task { await model.unlock() } }
                    .buttonStyle(PrimaryButtonStyle())
                    .frame(maxWidth: 220)
            }
            .padding(.horizontal, 20)
        }
    }
}
