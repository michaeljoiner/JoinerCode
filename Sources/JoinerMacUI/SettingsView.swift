import SwiftUI
import AppKit
import JoinerProtocol

/// Settings window: the app's own look (the window's black at the Glass slider's opacity, cards
/// instead of grouped forms), so it reads as part of JoinerCode and follows the slider live.
struct SettingsView: View {
    /// Five tabs (design 5.3.8). Every card the seven old tabs held has a row on one of these.
    enum Page: String, CaseIterable, Identifiable {
        case general, accounts, agents, devices, advanced
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: "General"
            case .accounts: "Accounts"
            case .agents: "Agents"
            case .devices: "Devices"
            case .advanced: "Advanced"
            }
        }
        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .accounts: "person.2"
            case .agents: "square.stack.3d.up"
            case .devices: "iphone"
            case .advanced: "slider.horizontal.3"
            }
        }

        /// The tab for a saved or linked id, old ids included: Harnesses moved to Agents; Resources and
        /// App Store Connect to Advanced; Notifications to General, which has its switch. Anything else
        /// opens General.
        static func resolve(_ id: String) -> Page {
            if let p = Page(rawValue: id) { return p }
            switch id {
            case "harnesses": return .agents
            case "resources", "appStore": return .advanced
            default: return .general
            }
        }
    }

    @AppStorage("settingsPage") private var page = Page.general.rawValue
    @State private var hover: Page?

    var body: some View {
        // Demo screenshots of the add-account sheet show Accounts without changing the saved page.
        let current = CommandLine.arguments.contains("--demo-screen=add-account") ? .accounts : Page.resolve(page)
        let f = UIScale.shared.factor
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Color.clear.frame(height: 30) // close button
                ForEach(Page.allCases) { p in
                    let on = p == current
                    Button { page = p.rawValue } label: {
                        HStack(spacing: 11) {
                            Image(systemName: p.symbol).font(JC.ui(JC.Size.body)).frame(width: 18 * f)
                            // Wraps at a word instead of truncating when the sidebar is narrow for the text size.
                            Text(p.title).font(JC.ui(JC.Size.body, weight: on ? .semibold : .regular))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(on ? Color.primary : Color.primary.opacity(0.78))
                        .padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: 34)
                        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous)
                            .fill(on ? JC.Fill.selected : (hover == p ? JC.Fill.hover : Color.clear)))
                        .contentShape(RoundedRectangle(cornerRadius: JC.Radius.card))
                    }
                    .buttonStyle(.plain)
                    .onHover { hover = $0 ? p : (hover == p ? nil : hover) }
                }
                Spacer()
            }
            .padding(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
            .frame(width: 204 * f)
            // The window's black, like the main window's sidebar, with a hairline at its edge.
            .overlay(alignment: .trailing) { Rectangle().fill(QI.separator).frame(width: QI.Metric.hairline) }

            Group {
                switch current {
                case .general: GeneralSettings()
                case .accounts: AccountsSettings()
                case .agents: HarnessSettings()
                case .devices: DevicesSettings()
                case .advanced: AdvancedSettings()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassSurface(.content, in: Rectangle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassSurface(.window, in: Rectangle())
        .background(SettingsWindowConfigurator())
        .foregroundStyle(Color.primary)
        .tint(JC.blue)
        .ignoresSafeArea()
        // Sized below the title bar inset; the content above runs up under the hidden title bar.
        // The window grows with the text size so the pages keep the same proportions.
        .frame(width: 800 * f, height: min(560 * f, 760))
        .navigationTitle(current.title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar(removing: .title)
    }
}

/// Same window treatment as the main window: translucent, content under a hidden title bar,
/// movable by its background.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            Self.configure(v.window)
            // Don't open with the first account name selected for editing.
            v.window?.makeFirstResponder(nil)
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { Self.configure(nsView.window) }
    }

    @MainActor
    static func configure(_ w: NSWindow?) {
        guard let w else { return }
        w.titlebarAppearsTransparent = true
        w.titleVisibility = .hidden
        w.styleMask.insert(.fullSizeContentView)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.isMovableByWindowBackground = true
        w.toolbar = nil
        // Close only: a settings window has nothing to minimize or zoom.
        w.styleMask.remove(.miniaturizable)
        for b in [NSWindow.ButtonType.miniaturizeButton, .zoomButton] {
            w.standardWindowButton(b)?.isHidden = true
            w.standardWindowButton(b)?.isEnabled = false
        }
    }
}

// MARK: Building blocks

/// A scrolling page with the app's title style.
struct SettingsPage<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        // The scroll view starts below the title bar: under it, macOS draws an opaque scroll edge
        // band that the main window doesn't have.
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(title).pageTitle()
                content
            }
            .padding(EdgeInsets(top: 10, leading: 28, bottom: 28, trailing: 28))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
        .scrollEdgeEffectHidden(true, for: .top)
        .padding(.top, 30)
    }
}

/// A titled card of rows separated by hairlines, with an optional note under it.
struct SettingsCard<Header: View, Content: View>: View {
    @ViewBuilder var header: Header
    var footer: String?
    @ViewBuilder var content: Content

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content) where Header == SectionLabel {
        self.header = SectionLabel(title)
        self.footer = footer
        self.content = content()
    }

    init(footer: String? = nil, @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.header = header()
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header.padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Rectangle().fill(JC.Fill.hairline).frame(height: 1).padding(.leading, 14)
                        }
                        row.padding(.horizontal, 14).padding(.vertical, 9)
                            .frame(minHeight: 44, alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
            .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(JC.Fill.hairline, lineWidth: 1))
            if let footer {
                Text(footer).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
                    .padding(.top, 1)
            }
        }
    }
}

/// Title on the left, control on the right.
struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var trailing: Trailing

    private var label: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(JC.ui(JC.Size.body))
            if let subtitle { Text(subtitle).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary) }
        }
    }

    /// Title left and control right while both fit on one line; otherwise the control drops under the
    /// title (and the title may wrap at words), so nothing truncates at large text sizes.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                label.fixedSize()
                Spacer(minLength: 12)
                trailing.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                label.fixedSize(horizontal: false, vertical: true)
                trailing
            }
        }
    }
}

/// A switch row.
struct SettingsToggle: View {
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle) {
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

/// Height of buttons and fields; grows with the text size so labels never get clipped.
enum SettingsMetrics {
    @MainActor static var control: CGFloat { max(28, 22 * UIScale.shared.factor) }
}

extension View {
    /// Text field look: plain text on a subtle fill.
    func settingsField(width: CGFloat? = nil, mono: Bool = false) -> some View {
        self.textFieldStyle(.plain)
            .font(mono ? JC.mono(JC.Size.bodySmall) : JC.ui(JC.Size.body))
            .padding(.horizontal, 10).frame(width: width.map { $0 * max(1, UIScale.shared.factor) }, height: SettingsMetrics.control)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
            .overlay(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).strokeBorder(JC.Fill.hairline, lineWidth: 1))
    }

    /// Secondary action: the app's small glass pill.
    func settingsButton() -> some View {
        buttonStyle(RectButtonStyle(kind: .plain, height: SettingsMetrics.control, radius: JC.Radius.row)).fixedSize()
    }

    /// Main action: the white capsule used for "+ Agent".
    func settingsPrimaryButton() -> some View {
        buttonStyle(RectButtonStyle(kind: .primary, height: SettingsMetrics.control, radius: JC.Radius.row)).fixedSize()
    }

    /// Destructive action: outlined, red text.
    func settingsDestructiveButton() -> some View {
        buttonStyle(RectButtonStyle(kind: .outline, height: SettingsMetrics.control, radius: JC.Radius.row)).foregroundStyle(JC.redText).fixedSize()
    }
}

/// Small square icon button (minus, plus, remove).
struct SettingsIconButton: View {
    let symbol: String
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(JC.ui(JC.Size.caption, weight: .semibold)).frame(width: SettingsMetrics.control, height: SettingsMetrics.control)
                .glassSurface(.pill, cornerRadius: JC.Radius.row)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: Pages

struct GeneralSettings: View {
    @AppStorage(GlassSettings.key) private var intensity = GlassSettings.defaultValue
    @AppStorage(LoginItems.defaultsKey) private var startAtLogin = true
    @AppStorage("notifyAttention") private var notifyAttention = true
    @AppStorage("notifyDone") private var notifyDone = true
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsPage(title: "General") {
            SettingsCard("Startup", footer: "Opens JoinerCode when you log in and starts its background service, so your phone can reach your agents over Tailscale right away. The service restarts itself if it ever crashes.") {
                SettingsToggle(title: "Open at login", isOn: $startAtLogin)
                    .onChange(of: startAtLogin) { _, on in Task.detached { LoginItems.apply(enabled: on) } }
            }

            SettingsCard("Window", footer: "Solid is pure black. Toward Clear, what's behind the window shows through the whole window evenly, blurred and darkened. Text size applies to the whole app and the terminals.") {
                SettingsRow(title: "Glass") {
                    HStack(spacing: 10) {
                        Text("Solid").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                        Slider(value: $intensity, in: 0...1).controlSize(.small).frame(width: 220)
                        Text("Clear").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    }
                }
                SettingsRow(title: "Text size") {
                    HStack(spacing: 6) {
                        SettingsIconButton(symbol: "minus", help: "Smaller (⌘−)") { model.zoom(.out) }
                            .disabled(!UIScale.shared.canZoomOut)
                        Text(UIScale.shared.percent)
                            .font(JC.mono(JC.Size.bodySmall)).monospacedDigit().frame(minWidth: JC.z(48))
                        SettingsIconButton(symbol: "plus", help: "Larger (⌘+)") { model.zoom(.in) }
                            .disabled(!UIScale.shared.canZoomIn)
                        Button("Actual size") { model.zoom(.reset) }.settingsButton().disabled(UIScale.shared.isActualSize)
                    }
                }
            }

            TerminalStyleSettingsCard()

            SettingsCard("Notifications", footer: "Notifies you when an agent needs you or finishes while JoinerCode is in the background. Advanced has the details. The Dock badge always shows how many agents need you.") {
                SettingsToggle(title: "Notifications", isOn: Binding(
                    get: { notifyAttention || notifyDone },
                    set: { notifyAttention = $0; notifyDone = $0 }))
            }

            SoundSettingsCard()
        }
    }
}

/// Mute all sound, with the tap's status. In General.
struct SoundSettingsCard: View {
    var body: some View {
        SettingsCard("Sound", footer: "Mutes JoinerCode's own sounds and the audio of every simulator, emulator, agent tool and browser it runs. Also in the Control menu (⌥⌘M), the menu bar and the Devices panel. macOS asks once for System Audio Recording permission, which muting other processes needs.") {
            SettingsToggle(title: "Mute all sound", isOn: Binding(get: { SoundMute.shared.isMuted }, set: { SoundMute.shared.setMuted($0) }))
            MuteStatusNote()
        }
    }
}

struct AccountsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var found: [AppModel.FoundLogin] = []
    @State private var adding: HarnessInfo?
    private let note = "Log in opens the harness with that account's settings and tells you what to type. Each harness keeps its own login; JoinerCode never copies or reads credentials. Which logins work where follows each provider's terms, last checked \(SubscriptionPolicy.checked)."

    var body: some View {
        let harnesses = model.store.harnesses.filter(\.supportsAccounts)
        SettingsPage(title: "Accounts") {
            if !found.isEmpty {
                SettingsCard("Claude logins found on this Mac",
                             footer: "These folders are already signed in. Adding them uses the same login, so there's nothing to sign in again.") {
                    ForEach(found) { f in
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                Text(f.label).font(JC.ui(JC.Size.body))
                                Text(abbreviatedPath(f.path)).font(JC.mono(JC.Size.label)).foregroundStyle(JC.secondary)
                                Spacer(minLength: 8)
                                if let org = f.organization { Text(org).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary) }
                            }
                            .fixedSize()
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(f.label).font(JC.ui(JC.Size.body))
                                    Spacer(minLength: 8)
                                    if let org = f.organization { Text(org).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary) }
                                }
                                Text(abbreviatedPath(f.path)).font(JC.mono(JC.Size.label)).foregroundStyle(JC.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Add \(found.count == 1 ? "it" : "all \(found.count)")") {
                            model.importClaudeLogins(found); found = []
                        }
                        .settingsPrimaryButton()
                    }
                }
            }
            ForEach(harnesses) { h in
                let accounts = model.store.accounts.filter { $0.harnessID == h.id }
                SettingsCard {
                    HStack(spacing: 8) {
                        HarnessLogo(harnessID: h.id, glyph: h.glyph, size: 14)
                        SectionLabel(h.displayName).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button { adding = h } label: { Label("Add account", systemImage: "plus") }
                            .settingsButton()
                    }
                } content: {
                    if accounts.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("No accounts yet").font(JC.ui(JC.Size.body))
                            Text("Add one to run \(h.displayName) agents under their own login.")
                                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        ForEach(accounts) { a in AccountRow(account: a, harness: h) }
                    }
                }
            }
            if harnesses.isEmpty {
                SettingsCard("Accounts") {
                    Text("No installed harness supports separate accounts.").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(note).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            if let error = model.store.lastError {
                Text(error).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            // Demo screenshots (`--demo-screen=add-account`) open the sheet for the first harness.
            if model.isDemo, CommandLine.arguments.contains("--demo-screen=add-account") { adding = harnesses.first }
        }
        // The login files are read off the main actor, on open and whenever the accounts change.
        .task(id: model.store.accounts) {
            let logins = model.isDemo ? [] : await model.loadClaudeLogins()
            if !Task.isCancelled { found = logins }
        }
        .sheet(item: $adding) { h in
            AddAccountSheet(harness: h).environment(model)
        }
    }
}

/// Adds an account to one harness: a name, then which login it uses. Only logins the provider's terms
/// allow in that harness can be picked; the rest fold under one line that gives each reason and source.
private struct AddAccountSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let harness: HarnessInfo
    @State private var label = ""
    @State private var choice: Login?
    @State private var showBlocked = false

    struct Login: Hashable { var provider: AccountProvider; var auth: AccountAuth }

    private var logins: [Login] {
        AccountProvider.allCases.flatMap { p in
            AccountAuth.allCases.filter { !(p == .other && $0 == .subscription) }.map { Login(provider: p, auth: $0) }
        }
    }
    private func reason(_ l: Login) -> String? { SubscriptionPolicy.reason(provider: l.provider, auth: l.auth, harness: harness.id) }

    var body: some View {
        let f = UIScale.shared.factor
        let allowed = logins.filter { reason($0) == nil }
        let blocked = logins.filter { reason($0) != nil }
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                HarnessLogo(harnessID: harness.id, glyph: harness.glyph, size: 16)
                Text("Add a \(harness.displayName) account").font(JC.ui(JC.Size.subheading, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("Name")
                TextField("Name", text: $label, prompt: Text("Work, Personal..."))
                    .labelsHidden().settingsField()
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("Login")
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(allowed.enumerated()), id: \.element) { i, l in
                        if i > 0 { Rectangle().fill(JC.Fill.hairline).frame(height: 1) }
                        loginOption(l)
                    }
                }
                .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
                .overlay(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).strokeBorder(JC.Fill.hairline, lineWidth: 1))
                if let c = choice {
                    Text(SubscriptionPolicy.loginHint(harness: harness.id, provider: c.provider, auth: c.auth))
                        .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !blocked.isEmpty { blockedList(blocked) }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.settingsButton().keyboardShortcut(.cancelAction)
                Button("Add account") { add() }.settingsPrimaryButton().disabled(!canAdd)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460 * f)
        .background(QI.sidebar)
        .preferredColorScheme(.dark)
        .onAppear { if choice == nil { choice = allowed.first } }
    }

    private var canAdd: Bool { !label.trimmingCharacters(in: .whitespaces).isEmpty && choice != nil }

    /// "Claude Pro, Max or Team" for a plan, "Anthropic" for a key: a key isn't tied to the plan.
    private func title(_ l: Login) -> String {
        l.provider == .other ? "Another provider" : l.auth == .subscription ? l.provider.subscriptionName : l.provider.displayName
    }

    private func loginOption(_ l: Login) -> some View {
        let on = choice == l
        return Button { choice = l } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle").font(JC.ui(JC.Size.small))
                    .foregroundStyle(on ? JC.blueText : JC.secondary)
                Text(title(l)).font(JC.ui(JC.Size.body))
                Spacer(minLength: 8)
                Text(l.auth.displayName).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Use a \(l.provider.displayName) \(l.auth.displayName.lowercased()) in \(harness.displayName)")
    }

    /// Logins the terms rule out here, folded to one line; open, each with its reason and a link.
    private func blockedList(_ blocked: [Login]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.snappy(duration: 0.2)) { showBlocked.toggle() } } label: {
                HStack(spacing: 5) {
                    DisclosureChevron(open: showBlocked)
                    Text("\(blocked.count) more not allowed in \(harness.displayName)").font(JC.ui(JC.Size.label))
                }
                .foregroundStyle(JC.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showBlocked {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(blocked, id: \.self) { l in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(title(l)) · \(l.auth.displayName)").font(JC.ui(JC.Size.label, weight: .medium))
                                    .foregroundStyle(JC.secondaryStrong)
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(reason(l) ?? "").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if let url = SubscriptionPolicy.source(provider: l.provider, auth: l.auth) {
                                        Link("Terms", destination: url).font(JC.ui(JC.Size.caption))
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private func add() {
        guard let c = choice else { return }
        model.addAccount(harness: harness, label: label.trimmingCharacters(in: .whitespaces), provider: c.provider, auth: c.auth)
        dismiss()
    }
}

/// One account. The name is editable in place (Return or leaving the field saves it). Wide: name and
/// provider on the left, usage in a fixed column, actions on the right. Narrow or large text: two lines.
private struct AccountRow: View {
    @Environment(AppModel.self) private var model
    let account: Account
    let harness: HarnessInfo
    @State private var label = ""
    @State private var confirmRemove = false
    @FocusState private var editing: Bool

    private var detail: String {
        let s = "\(account.effectiveProvider.displayName) \(account.effectiveAuth.displayName.lowercased())"
        return account.configDir == nil ? s + "\nSystem login" : s
    }
    private var loginHint: String {
        SubscriptionPolicy.loginHint(harness: account.harnessID, provider: account.effectiveProvider, auth: account.effectiveAuth)
    }

    private var nameField: some View {
        TextField("Account name", text: $label, prompt: Text("Account name"))
            .labelsHidden().textFieldStyle(.plain).font(JC.ui(JC.Size.body))
            .focused($editing)
            .onSubmit(save)
            .onChange(of: editing) { _, now in if !now { save() } }
            .help("Click to rename")
    }

    private var identity: some View {
        HStack(spacing: 10) {
            Dot(color: Color(hex: account.colorHex), size: 8)
            VStack(alignment: .leading, spacing: 2) {
                nameField
                Text(detail).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(account.configDir == nil ? "Uses \(harness.displayName)'s own login on this Mac. \(loginHint)" : loginHint)
            }
        }
    }

    private var usage: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let u = account.usage, let f = u.fraction { usageLine(u, f) }
            if let u = account.weeklyUsage, let f = u.fraction { usageLine(u, f) }
            if (account.usage?.fraction ?? account.weeklyUsage?.fraction) == nil {
                Text("No usage data").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary.opacity(0.8))
            }
        }
    }

    private func usageLine(_ u: UsageSnapshot, _ f: Double) -> some View {
        let s = UIScale.shared.factor
        return HStack(spacing: 8) {
            Text(u.windowLabel == "weekly" ? "Week" : u.windowLabel).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                .frame(width: 34 * s, alignment: .leading)
            SegmentBar(segments: [(min(1, max(0, f)), UsagePace.color(f))], height: 4).frame(width: 56 * s)
            Text("\(Int((f * 100).rounded()))%").font(JC.ui(JC.Size.small)).monospacedDigit().foregroundStyle(JC.secondaryStrong)
                .frame(width: 36 * s, alignment: .trailing)
        }
        .fixedSize()
        .help("Used of the \(u.windowLabel) window")
    }

    private var loginButton: some View {
        Button("Log in…") { model.login(account: account) }
            .settingsButton()
            .help("Opens \(harness.displayName) in this account's environment. \(loginHint)")
    }

    private var moreMenu: some View {
        let h = SettingsMetrics.control
        return Menu {
            Button("Remove account…", role: .destructive) { confirmRemove = true }
        } label: {
            Image(systemName: "ellipsis").font(JC.ui(JC.Size.small, weight: .semibold)).frame(width: h, height: h)
                .glassSurface(.pill, cornerRadius: JC.Radius.row).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("More")
    }

    var body: some View {
        let s = UIScale.shared.factor
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                // Fixed columns, so every row of a table lines up and the layout choice is the same for all of them.
                identity.frame(width: 180 * s, alignment: .leading)
                Spacer(minLength: 0)
                usage.frame(width: 142 * s, alignment: .leading)
                loginButton
                moreMenu
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    identity.frame(maxWidth: .infinity, alignment: .leading)
                    moreMenu
                }
                HStack(spacing: 14) {
                    usage
                    Spacer(minLength: 8)
                    loginButton
                }
            }
        }
        .onAppear { label = account.label }
        .onChange(of: account.label) { _, new in if !editing { label = new } }
        .confirmationDialog("Remove \(account.label)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove account", role: .destructive) { model.send(.removeAccount(id: account.id)) }
        } message: {
            Text("JoinerCode forgets this account. Agents already running under it keep going. The login itself stays on disk.")
        }
    }

    private func save() {
        let name = label.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { label = account.label; return }
        guard name != account.label else { return }
        var a = account
        a.label = name
        model.send(.upsertAccount(a))
    }
}

/// Settings > Agents: where new agents start, the harnesses with their versions, updates and launch
/// defaults, and the cards about what agents can reach.
struct HarnessSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("autoRestartForUpdates") private var autoRestart = false
    @State private var expanded: HarnessID?
    @State private var notes: [HarnessID: HarnessReleaseNotes] = [:]
    @State private var notesError: [HarnessID: String] = [:]
    @State private var loadingNotes: Set<HarnessID> = []
    @State private var updateError: [HarnessID: String] = [:]

    var body: some View {
        SettingsPage(title: "Agents") {
            if model.has(DaemonFeature.chatFirst) { StartInCard() }
            SettingsCard("Updates", footer: "With Auto-update on, a harness updates itself when a new version is out and none of its agents is working. If one is, the update waits and runs when they finish. Running agents keep the old version until they restart; with Restart idle agents after updates on, each one restarts the next time it's idle and picks its conversation back up. Agents that are working or waiting on you are never interrupted.") {
                SettingsRow(title: "Check for updates",
                            subtitle: model.store.harnesses.compactMap(\.lastCheckedAt).max().map {
                                let age = $0.compactAge
                                return age == "now" ? "Checked just now" : "Checked \(age) ago"
                            }) {
                    Button("Check now") { model.send(.checkHarnessUpdates) }.settingsButton()
                }
                SettingsToggle(title: "Restart idle agents after updates", isOn: $autoRestart)
                    .onChange(of: autoRestart) { _, on in if on { model.autoRestartForUpdatesIfNeeded() } }
            }
            if let error = model.store.lastError {
                Text(error).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText)
            }
            SettingsCard("Installed", footer: "Defaults sets the model, effort and compaction new agents and coordinators of a harness start with. A project can override them from its menu in the sidebar.") {
                ForEach(model.store.harnesses.filter { $0.id != "generic" }) { h in
                    VStack(alignment: .leading, spacing: 8) {
                        row(h)
                        if expanded == h.id { notesView(h) }
                    }
                }
            }
            XcodeToolsCard()
            AllowedRulesCard()
            AgentCapabilitiesCard()
            if model.store.harnesses.contains(where: { $0.id == "agy" && $0.installed }) {
                AgyPluginCard(cliPath: model.joinerCLIPath)
            }
        }
    }

    private func info(_ h: HarnessInfo) -> some View {
        HStack(spacing: 12) {
            HarnessLogo(harnessID: h.id, glyph: h.glyph, size: 16)
                .frame(width: 28 * UIScale.shared.factor, height: 28 * UIScale.shared.factor)
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
            VStack(alignment: .leading, spacing: 2) {
                Text(h.displayName).font(JC.ui(JC.Size.body))
                Text(versionText(h)).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                if let line = stateLine(h) {
                    Text(line.text).font(JC.ui(JC.Size.label)).foregroundStyle(line.failed ? JC.redText : JC.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private func controls(_ h: HarnessInfo) -> some View {
        if h.installed {
            HStack(spacing: 12) {
                if h.latestVersion != nil || h.updateMethod != nil {
                    Button(expanded == h.id ? "Hide notes" : "Notes") { toggleNotes(h) }.settingsButton()
                }
                if h.updateMethod != nil {
                    Toggle("Auto-update", isOn: Binding(get: { h.autoUpdate == true },
                                                        set: { model.send(.setHarnessAutoUpdate(id: h.id, enabled: $0)) }))
                        .toggleStyle(.switch).controlSize(.small).font(JC.ui(JC.Size.label)).fixedSize()
                        .help("Update \(h.displayName) on its own when no agent of it is working")
                }
                if !(h.models ?? []).isEmpty || !(h.effortLevels ?? []).isEmpty {
                    Menu("Defaults") {
                        LaunchDefaultsMenuItems(harness: h, current: h.launchDefaults, parent: nil, parentName: "Built-in") {
                            model.send(.setHarnessLaunchDefaults(id: h.id, defaults: $0))
                        }
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).font(JC.ui(JC.Size.label)).fixedSize()
                    .help("Model, effort and compaction new \(h.displayName) agents start with. A project can override them from its menu in the sidebar.")
                }
                trailing(h)
            }
        }
    }

    private func row(_ h: HarnessInfo) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                info(h).fixedSize()
                Spacer(minLength: 12)
                controls(h).fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                info(h).fixedSize(horizontal: false, vertical: true)
                controls(h)
            }
        }
    }

    @ViewBuilder private func trailing(_ h: HarnessInfo) -> some View {
        switch h.updateState {
        case .updating?: JCSpinner(size: 14)
        case .queued?: Image(systemName: "clock").font(JC.ui(JC.Size.small, weight: .semibold)).foregroundStyle(JC.secondary)
        default:
            if h.updateAvailable {
                Button(h.updateState == .failed ? "Try again" : "Update") { update(h) }.settingsPrimaryButton()
            } else {
                Image(systemName: "checkmark").font(JC.ui(JC.Size.small, weight: .semibold)).foregroundStyle(JC.green)
            }
        }
    }

    private func update(_ h: HarnessInfo) {
        updateError[h.id] = nil
        Task {
            do { _ = try await model.store.request(.updateHarness(id: h.id), timeout: .seconds(900)) }
            catch { updateError[h.id] = error.localizedDescription }
        }
    }

    private func stateLine(_ h: HarnessInfo) -> (text: String, failed: Bool)? {
        if let e = updateError[h.id], h.updateState != .updating { return ("Update failed: \(e)", true) }
        switch h.updateState {
        case .updating?: return ("Updating...", false)
        case .queued?: return (h.updateNote ?? "Waiting for working agents to finish.", false)
        case .failed?: return ("Update failed: \(h.updateNote ?? "see the daemon log")", true)
        case nil: return nil
        }
    }

    private func toggleNotes(_ h: HarnessInfo) {
        if expanded == h.id { expanded = nil; return }
        expanded = h.id
        guard notes[h.id] == nil || h.latestVersion != notes[h.id]?.notes.first?.version, !loadingNotes.contains(h.id) else { return }
        loadingNotes.insert(h.id); notesError[h.id] = nil
        Task {
            do { notes[h.id] = try await model.store.request(.harnessReleaseNotes(id: h.id), as: HarnessReleaseNotes.self) }
            catch { notesError[h.id] = error.localizedDescription }
            loadingNotes.remove(h.id)
        }
    }

    @ViewBuilder private func notesView(_ h: HarnessInfo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if loadingNotes.contains(h.id) {
                JCSpinner(size: 14)
            } else if let r = notes[h.id] {
                HStack {
                    Text(h.updateAvailable ? "What's new since \(h.installedVersion ?? "your version")" : "Latest changes")
                        .font(JC.ui(JC.Size.label, weight: .semibold)).foregroundStyle(JC.secondary)
                    Spacer()
                    if let u = r.sourceURL.flatMap(URL.init(string:)) { Link(r.source, destination: u).font(JC.ui(JC.Size.label)) }
                    else { Text(r.source).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary) }
                }
                ForEach(r.notes) { n in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(([n.version, n.title].compactMap { $0 }).joined(separator: " · ")
                             + (n.publishedAt.map { " · " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""))
                            .font(JC.ui(JC.Size.small, weight: .semibold))
                        if !n.body.isEmpty { MarkdownView(source: n.body) }
                    }
                }
            } else {
                Text(notesError[h.id] ?? "No release notes found.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.inset))
    }

    private func versionText(_ h: HarnessInfo) -> String {
        guard h.installed else { return "Not installed" }
        let installed = h.installedVersion.map { "Installed \($0)" } ?? "Installed"
        if let latest = h.latestVersion { return installed + (h.updateAvailable ? " · latest \(latest)" : " · up to date") }
        return installed
    }
}

/// The "Start in" choice of design 3.4: one master switch over `HarnessLaunchDefaults.startIn` for every
/// harness with a chat driver, and a picker per harness under it.
enum StartInSetting {
    /// Harnesses the switch covers: installed, with a chat driver.
    static func covered(_ harnesses: [HarnessInfo]) -> [HarnessInfo] {
        harnesses.filter { $0.installed && $0.chatDriver != nil }
    }

    /// The master switch reads on when every covered harness is set to the terminal.
    static func allTerminal(_ harnesses: [HarnessInfo]) -> Bool {
        let list = covered(harnesses)
        return !list.isEmpty && list.allSatisfy { $0.launchDefaults?.startIn == HarnessLaunchDefaults.startInTerminal }
    }

    /// Where the harness starts now: its own choice, else the daemon's answer.
    static func startsInChat(_ h: HarnessInfo) -> Bool {
        if let s = h.launchDefaults?.startIn { return s == HarnessLaunchDefaults.startInChat }
        return h.startsInChat ?? true
    }

    /// The harness's defaults with `startIn` set (nil clears it), or nil when nothing is left to store.
    static func defaults(_ h: HarnessInfo, startIn: String?) -> HarnessLaunchDefaults? {
        var d = h.launchDefaults ?? HarnessLaunchDefaults()
        d.startIn = startIn
        return d.isEmpty ? nil : d
    }
}

/// Settings > Agents: "Start new agents in the terminal", with a Chat or Terminal choice per harness.
private struct StartInCard: View {
    @Environment(AppModel.self) private var model
    @State private var perHarness = false

    var body: some View {
        let list = StartInSetting.covered(model.store.harnesses)
        SettingsCard("New agents", footer: "New agents open in the Reader, where you can answer questions and approvals in place. With this on, they start in a terminal instead. Either way, the agent's menu has Open in Terminal and Back to chat, and the launcher can choose for one agent. Coordinators start in the terminal.") {
            SettingsToggle(title: "Start new agents in the terminal", isOn: Binding(
                get: { StartInSetting.allTerminal(model.store.harnesses) },
                set: { on in
                    for h in list {
                        set(h, on ? HarnessLaunchDefaults.startInTerminal : nil)
                    }
                }))
            if !list.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Button { withAnimation(.snappy(duration: 0.2)) { perHarness.toggle() } } label: {
                        HStack(spacing: 5) {
                            DisclosureChevron(open: perHarness)
                            Text("Per harness").font(JC.ui(JC.Size.label))
                        }
                        .foregroundStyle(JC.secondary).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if perHarness {
                        ForEach(list) { h in
                            SettingsRow(title: h.displayName) {
                                JCSegmented(items: [JCSegment(value: true, title: "Chat"), JCSegment(value: false, title: "Terminal")],
                                            selection: StartInSetting.startsInChat(h)) {
                                    set(h, $0 ? HarnessLaunchDefaults.startInChat : HarnessLaunchDefaults.startInTerminal)
                                }
                                .accessibilityLabel("\(h.displayName) starts in")
                            }
                        }
                    }
                }
            }
        }
    }

    private func set(_ h: HarnessInfo, _ startIn: String?) {
        model.send(.setHarnessLaunchDefaults(id: h.id, defaults: StartInSetting.defaults(h, startIn: startIn)))
    }
}

/// Opt-in install of the JoinerCode plugin for Antigravity CLI. agy has no per-launch way to add an MCP
/// server or skills, so this writes one plugin into ~/.gemini/config/plugins (through `joiner agy-plugin`).
private struct AgyPluginCard: View {
    let cliPath: String
    @State private var installed = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        SettingsCard("Antigravity", footer: error ?? "Adds the JoinerCode plugin to ~/.gemini/config/plugins. Agents you start in JoinerCode get its tools and skills scoped to their session. agy started outside JoinerCode also sees the tools, without a session.") {
            SettingsRow(title: "JoinerCode tools in agy", subtitle: busy ? "Working..." : (installed ? "Plugin installed" : "Not installed")) {
                Toggle("JoinerCode tools in agy", isOn: Binding(get: { installed }, set: { run($0 ? ["install", "--cli", cliPath] : ["remove"]) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(busy)
            }
        }
        .task { run(["status"]) }
    }

    private func run(_ args: [String]) {
        busy = true
        let cli = cliPath
        Task {
            let r = await Self.joiner(cli, ["agy-plugin"] + args)
            let status = await Self.joiner(cli, ["agy-plugin", "status"])
            installed = status.ok && status.out.hasPrefix("installed")
            error = r.ok ? nil : (r.out.isEmpty ? "joiner agy-plugin failed." : r.out)
            busy = false
        }
    }

    private static func joiner(_ cli: String, _ args: [String]) async -> (ok: Bool, out: String) {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: cli)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            do { try p.run() } catch { return (false, error.localizedDescription) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
    }
}

/// Settings > Advanced: resources and admission, build Macs, App Store Connect, notification detail
/// and the Changes view switch.
struct AdvancedSettings: View {
    @AppStorage("showChangesView") private var showChangesView = true

    var body: some View {
        SettingsPage(title: "Advanced") {
            ResourceCards()
            BuildMacsCard()
            AppStoreConnectCards()
            NotificationDetailCard()
            SettingsCard("Agent view", footer: "Adds Changes next to the Reader or the terminal: a read-only diff of what the agent changed.") {
                SettingsToggle(title: "Show the Changes view", isOn: $showChangesView)
            }
        }
    }
}

/// Live resources and the admission policy. In Advanced.
struct ResourceCards: View {
    @Environment(AppModel.self) private var model
    @State private var draft = AdmissionPolicy.default
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsCard("Resources") {
                if let s = model.store.system {
                    meter("Memory", value: Double(s.memoryUsedBytes) / Double(max(1, s.memoryTotalBytes)),
                          text: "\(formattedGB(s.memoryUsedBytes)) of \(formattedGB(s.memoryTotalBytes))")
                    meter("CPU", value: s.cpuUsage, text: "\(Int(s.cpuUsage * 100))%")
                    value("Disk free", formattedGB(s.diskFreeBytes))
                    value("Devices", "\(s.devices.count) of \(s.maxDevices)")
                    value("Heavy jobs", s.heavyJobs.isEmpty ? "none" : s.heavyJobs.map(\.command).joined(separator: ", "))
                    value("Verdict", ([s.verdict.level.rawValue] + s.verdict.reasons).joined(separator: " · "))
                } else {
                    Text("Waiting for the daemon").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                }
            }
            SettingsCard("Admission") {
                stepper("Booted devices (iOS + Android)", "\(draft.maxBootedDevices)", value: $draft.maxBootedDevices, in: 0...6)
                SettingsRow(title: "Heavy jobs", subtitle: draft.heavyJobMode == .strict
                            ? "One build, test run or encode at a time, across all agents."
                            : "Several at once while memory has room. Archives, Gradle, ffmpeg and local ML run alone; any memory pressure stops a second job.") {
                    JCSegmented(items: [JCSegment(value: HeavyJobMode.shared, title: "Shared"), JCSegment(value: HeavyJobMode.strict, title: "One at a time")],
                                selection: draft.heavyJobMode ?? .shared) { draft.heavyJobMode = $0 }
                        .accessibilityLabel("Heavy jobs")
                }
                if draft.heavyJobMode != .strict {
                    stepper("At most at once", "\(min(draft.maxConcurrentHeavyJobs, AdmissionPolicy.sharedHeavyJobCap))",
                            value: $draft.maxConcurrentHeavyJobs, in: 1...AdmissionPolicy.sharedHeavyJobCap)
                }
                SettingsRow(title: "Hold heavy work above") {
                    HStack(spacing: 10) {
                        Slider(value: $draft.holdAtMemoryUsedFraction, in: 0.5...0.95, step: 0.01).controlSize(.small).frame(width: 180)
                        Text("\(Int(draft.holdAtMemoryUsedFraction * 100))% RAM").font(JC.ui(JC.Size.small)).monospacedDigit()
                            .foregroundStyle(JC.secondaryStrong).lineLimit(1).fixedSize().frame(minWidth: 64 * UIScale.shared.factor, alignment: .trailing)
                    }
                }
                stepper("Keep disk free", "\(Int(draft.minFreeDiskBytes / 1_000_000_000)) GB",
                        value: Binding(get: { Int(draft.minFreeDiskBytes / 1_000_000_000) },
                                       set: { draft.minFreeDiskBytes = UInt64($0) * 1_000_000_000 }), in: 5...200, step: 5)
            }
        }
        .onAppear { draft = model.store.policy; loaded = true }
        .onChange(of: draft) { _, new in if loaded && new != model.store.policy { model.send(.setAdmissionPolicy(new)) } }
        .onChange(of: model.store.policy) { _, new in if new != draft { draft = new } }
    }

    private func meter(_ title: String, value: Double, text: String) -> some View {
        let f = min(1, max(0, value))
        return SettingsRow(title: title) {
            HStack(spacing: 10) {
                SegmentBar(segments: [(f, UsagePace.color(f))], height: 4).frame(width: 160)
                Text(text).font(JC.ui(JC.Size.small)).monospacedDigit().foregroundStyle(JC.secondaryStrong)
                    .lineLimit(1).fixedSize().frame(minWidth: 110 * UIScale.shared.factor, alignment: .trailing)
            }
        }
    }

    private func value(_ title: String, _ v: String) -> some View {
        SettingsRow(title: title) {
            Text(v).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondaryStrong).lineLimit(2).multilineTextAlignment(.trailing)
        }
    }

    private func stepper(_ title: String, _ shown: String, value: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1) -> some View {
        SettingsRow(title: title) {
            HStack(spacing: 10) {
                Text(shown).font(JC.ui(JC.Size.bodySmall)).monospacedDigit().foregroundStyle(JC.secondaryStrong)
                Stepper(title, value: value, in: range, step: step).labelsHidden().controlSize(.small)
            }
        }
    }
}

/// Which notifications JoinerCode sends. In Advanced; General has the one switch.
struct NotificationDetailCard: View {
    @AppStorage("notifyAttention") private var attention = true
    @AppStorage("notifyDone") private var done = true
    @AppStorage("notifySound") private var sound = true

    var body: some View {
        SettingsCard("Notifications",
                     footer: "Sent while the app is in the background. Permission notifications carry Allow and Deny. Questions carry up to three answer buttons and a reply field.") {
            SettingsToggle(title: "An agent needs you", subtitle: "Permissions and questions", isOn: $attention)
            SettingsToggle(title: "An agent finishes", isOn: $done)
            SettingsToggle(title: "Play a sound", isOn: $sound)
        }
    }
}
