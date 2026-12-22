import AppKit
import SwiftUI
import WebKit
import JoinerProtocol
import JoinerCore

// The Showcase: what agents made for the owner to look at (plans, previews, reports, screenshots), saved
// with `page_save`. The same list and the same pages are on the phones.

extension AppModel {
    /// Lists the project's pages once; after that the daemon says when one is saved.
    func loadShowcase() async {
        guard store.daemonFeatures.contains(DaemonFeature.pages) || isDemo else { return }
        _ = try? await store.loadPages()
    }

    /// Opens a page in its project's panel. `current` is where to show it when its own project isn't here.
    func openShowcase(_ id: String, in current: ProjectID?) {
        let project = current ?? store.pages?.first { $0.id == id }?.projectID ?? currentProjectID
        guard let project else { return }
        showcasePage[project] = id
        pages[project] = nil
        if selection != .project(project) { select(.project(project)) }
        withAnimation(.smooth(duration: 0.25)) { panels[project] = .showcase }
    }

    /// Something was saved in the project since its Showcase was last open.
    func hasNewShowcase(in project: ProjectID) -> Bool {
        let seen = showcaseSeen[project] ?? showcaseSince
        return store.pages?.contains { $0.projectID == project && $0.updatedAt > seen } ?? false
    }

    func markShowcaseSeen(in project: ProjectID) {
        // The daemon's own time when there is one, so clocks needn't agree.
        showcaseSeen[project] = max(store.pages?.first { $0.projectID == project }?.updatedAt ?? .distantPast, showcaseSeen[project] ?? showcaseSince)
        if !isDemo { UserDefaults.standard.set(showcaseSeen, forKey: "showcaseSeen") }
    }

    /// Pages saved before this app knew about the Showcase aren't news.
    static func loadShowcaseSince(_ defaults: UserDefaults = .standard) -> Date {
        if let d = defaults.object(forKey: "showcaseSince") as? Date { return d }
        let now = Date.now
        defaults.set(now, forKey: "showcaseSince")
        return now
    }
}

/// A dot on the header's icon while the project has something new.
struct ShowcaseDot: View {
    @Environment(AppModel.self) private var model
    let project: ProjectID

    var body: some View {
        let new = model.hasNewShowcase(in: project)
        // Always there, so the list loads before there's a dot to show.
        Circle().fill(new ? JC.blue : .clear).frame(width: JC.z(7), height: JC.z(7)).offset(x: JC.z(-2), y: JC.z(2))
            .allowsHitTesting(false).accessibilityHidden(!new).accessibilityLabel("Something new")
        // Listed once per connection; events keep it current.
        .task(id: model.store.daemonFeatures) { await model.loadShowcase() }
    }
}

/// Side panel: the list, or one page.
struct ShowcasePanel: View {
    @Environment(AppModel.self) private var model
    let project: Project

    var body: some View {
        Group {
            if let id = model.showcasePage[project.id] {
                ShowcaseViewer(id: id) { model.showcasePage[project.id] = nil }.id(id)
            } else {
                ShowcaseList(project: project) { model.showcasePage[project.id] = $0.id }
            }
        }
        .onAppear { model.markShowcaseSeen(in: project.id) }
        .onChange(of: model.hasNewShowcase(in: project.id)) { _, new in if new { model.markShowcaseSeen(in: project.id) } }
    }
}

private struct ShowcaseList: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let open: (SavedPage) -> Void
    @AppStorage("showcaseAllProjects") private var everything = false
    @State private var problem: String?

    var body: some View {
        let all = model.store.pages
        let list = (all ?? []).filter { everything || $0.projectID == project.id }
        VStack(alignment: .leading, spacing: JC.z(12)) {
            HStack(spacing: JC.z(8)) {
                Text(SavedPage.collection).font(JC.ui(JC.Size.heading, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                JCSegmented(items: [JCSegment(value: false, title: "This project"), JCSegment(value: true, title: "All")],
                            selection: everything) { everything = $0 }
            }
            if list.isEmpty {
                Group {
                    if let problem { EmptyStateView(text: problem, actionTitle: "Try again") { Task { await load(again: true) } } }
                    else if all == nil, supported { ProgressView().controlSize(.small) }
                    else if !supported { EmptyStateView(text: "Restart JoinerCode's background service to use the \(SavedPage.collection).") }
                    else { EmptyStateView(text: "Ask an agent for a plan, a preview, a report or screenshots and it shows up here, and on your phone.") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: JC.z(2)) {
                        ForEach(list) { p in ShowcaseRow(page: p, showsProject: everything, open: { open(p) }, remove: { remove(p) }) }
                    }
                }
                .scrollIndicators(.never)
                .frame(maxHeight: .infinity)
            }
        }
        .padding(JC.z(16))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await load() }
    }

    private var supported: Bool { model.isDemo || model.store.daemonFeatures.contains(DaemonFeature.pages) }

    private func load(again: Bool = false) async {
        guard supported else { return }
        do { _ = try await model.store.loadPages(again: again); problem = nil } catch { problem = error.localizedDescription }
    }

    private func remove(_ p: SavedPage) {
        Task {
            do { _ = try await model.store.request(.removePage(id: p.id)); try await model.store.loadPages(again: true) }
            catch { problem = error.localizedDescription }
        }
    }
}

private struct ShowcaseRow: View {
    let page: SavedPage
    let showsProject: Bool
    let open: () -> Void
    let remove: () -> Void
    @State private var hover = false
    @State private var confirming = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: JC.z(10)) {
                Image(systemName: page.symbol).font(JC.ui(JC.Size.body)).foregroundStyle(QI.textMuted)
                    .frame(width: JC.z(20), height: JC.z(18))
                VStack(alignment: .leading, spacing: JC.z(2)) {
                    Text(page.title).font(JC.ui(JC.Size.body, weight: .medium)).foregroundStyle(QI.text).lineLimit(1)
                    if let s = page.summary { Text(s).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(QI.textMuted).lineLimit(2) }
                    Text(detail).font(JC.ui(JC.Size.caption)).foregroundStyle(QI.textMuted).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(8))
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(hover ? QI.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel([page.typeName, page.title, page.summary].compactMap { $0 }.joined(separator: ", "))
        .contextMenu {
            Button("Open", action: open)
            Button("Delete…", role: .destructive) { confirming = true }
        }
        .confirmationDialog("Delete \"\(page.title)\"?", isPresented: $confirming) {
            Button("Delete", role: .destructive, action: remove)
        } message: { Text("It goes from your phone too. The file it came from stays.") }
    }

    private var detail: String {
        [page.typeName, showsProject ? page.projectName : nil, page.agentTitle, page.updatedAt.formatted(.relative(presentation: .named)),
         (page.version ?? 1) > 1 ? "version \(page.version ?? 1)" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

/// One page. It stays as it was opened: a newer save is offered, not swapped in under the reader.
private struct ShowcaseViewer: View {
    @Environment(AppModel.self) private var model
    let id: String
    let back: () -> Void
    /// The version asked for; nil is the latest.
    @State private var wanted: Int?
    /// The latest version when the page was loaded.
    @State private var latest: Int?
    @State private var problem: String?
    @State private var view = ShowcaseWeb()

    var body: some View {
        let page = model.store.pages?.first { $0.id == id }
        VStack(spacing: JC.z(10)) {
            HStack(spacing: JC.z(6)) {
                button("chevron.left", "Back to the \(SavedPage.collection)", action: back)
                Text(page?.title ?? SavedPage.collection).font(JC.ui(JC.Size.bodySmall, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    .help(page?.title ?? "").frame(maxWidth: .infinity, alignment: .leading)
                if let versions = page?.versions, versions.count > 1 { versionMenu(versions) }
                button("arrow.up.forward.square", "Open in your browser", enabled: view.html != nil) { view.openInBrowser(named: page?.title ?? "page") }
            }
            if let wanted, wanted != page?.version {
                bar("Viewing version \(wanted)", "Show latest") { self.wanted = nil }
            } else if wanted == nil, let now = page?.version, let latest, now > latest {
                bar("New version", "Show") { Task { await load() } }
            }
            ZStack {
                ShowcaseWebView(web: view)
                if let problem {
                    EmptyStateView(text: problem, actionTitle: "Try again") { Task { await load() } }
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(QI.inset)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
        }
        .padding(EdgeInsets(top: JC.z(14), leading: JC.z(16), bottom: JC.z(16), trailing: JC.z(16)))
        .task(id: wanted) {
            let app = model
            view.openPage = { [weak app] id in app?.openShowcase(id, in: app?.currentProjectID) }
            await model.loadShowcase()
            await load()
        }
    }

    private func load() async {
        let version = wanted, now = model.store.pages?.first { $0.id == id }?.version
        do {
            let p = try await model.store.request(.readPage(id: id, version: version), as: FilePreview.self, timeout: .seconds(30))
            guard !Task.isCancelled, version == wanted else { return }
            view.show(p)
            problem = nil
            if version == nil { latest = now ?? 1 }
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
    }

    private func versionMenu(_ versions: [SavedPage.Version]) -> some View {
        let current = versions.first?.number ?? 1
        return Menu {
            ForEach(versions) { v in
                Button { wanted = v.number == current ? nil : v.number } label: {
                    let name = "Version \(v.number), \(v.at.formatted(date: .abbreviated, time: .shortened))"
                    if v.number == (wanted ?? current) { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
        } label: { Text("v\(wanted ?? current)").font(JC.ui(JC.Size.caption, weight: .medium)).monospacedDigit() }
            .menuStyle(.borderlessButton).fixedSize().help("Earlier versions").accessibilityLabel("Version \(wanted ?? current). Earlier versions")
    }

    private func bar(_ text: String, _ action: String, run: @escaping () -> Void) -> some View {
        HStack {
            Text(text).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(QI.textMuted)
            Spacer(minLength: 0)
            Button(action, action: run).settingsButton()
        }
        .padding(.leading, JC.z(12)).padding(.trailing, JC.z(6)).padding(.vertical, JC.z(5))
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(QI.inset))
    }

    private func button(_ symbol: String, _ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(JC.ui(JC.Size.caption, weight: .semibold))
                .frame(width: 26, height: 28)
                .foregroundStyle(enabled ? Color.primary : Color.primary.opacity(0.3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).help(label).accessibilityLabel(label)
    }
}

private struct ShowcaseWebView: NSViewRepresentable {
    let web: ShowcaseWeb
    func makeNSView(context: Context) -> WKWebView { web.view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

/// Shows saved copies and nothing else: no cookies or storage, no address of its own, and it never leaves
/// the page. A clicked link opens in the browser.
@MainActor @Observable
final class ShowcaseWeb: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var html: FilePreview?
    @ObservationIgnored var openPage: (String) -> Void = { _ in }
    @ObservationIgnored private(set) lazy var view: WKWebView = {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.preferences.javaScriptCanOpenWindowsAutomatically = false
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsMagnification = true
        return w
    }()

    func show(_ p: FilePreview) {
        html = p
        guard let blank = URL(string: "about:blank") else { return }
        view.load(Data((p.text ?? "").utf8), mimeType: p.mediaType, characterEncodingName: "utf-8", baseURL: blank)
    }

    /// A copy in a temporary folder, for the browser to open.
    func openInBrowser(named title: String) {
        guard let html else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: "JoinerCode Showcase", directoryHint: .isDirectory)
        let name = title.map { $0.isLetter || $0.isNumber || " -_".contains($0) ? $0 : "-" }.prefix(80)
        let file = folder.appending(path: String(name) + (html.mediaType == "image/svg+xml" ? ".svg" : ".html"))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data((html.text ?? "").utf8).write(to: file, options: .atomic)
            NSWorkspace.shared.open(file)
        } catch { NSSound.beep() }
    }

    enum Follow: Equatable { case stay, browser, page(String), refuse }

    /// What a request for `url` does. `clicked`: the owner followed a link. `main`: for the whole page.
    nonisolated static func follow(_ url: URL, clicked: Bool, main: Bool) -> Follow {
        if clicked, let id = SavedPage.id(fromLink: url.absoluteString) { return .page(id) }
        switch url.scheme?.lowercased() {
        case "about": return .stay
        case "data", "blob": return main ? .refuse : .stay
        case "http", "https", "mailto": return clicked ? .browser : .refuse
        default: return .refuse
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        return go(url, clicked: action.navigationType == .linkActivated, main: action.targetFrame?.isMainFrame ?? true) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { _ = go(url, clicked: action.navigationType == .linkActivated, main: true) }
        return nil
    }

    private func go(_ url: URL, clicked: Bool, main: Bool) -> Bool {
        switch Self.follow(url, clicked: clicked, main: main) {
        case .stay: return true
        case .browser: NSWorkspace.shared.open(url)
        case .page(let id): openPage(id)
        case .refuse: break
        }
        return false
    }
}

/// "View Launch plan" on a question that comes with a page.
struct ShowcaseAttentionButton: View {
    @Environment(AppModel.self) private var model
    let pageID: String
    let title: String?
    let sessionID: SessionID

    var body: some View {
        Button { model.openShowcase(pageID, in: model.store.session(sessionID)?.projectID) } label: {
            Label("View \(title ?? "page")", systemImage: "doc.richtext").lineLimit(1)
        }
        .settingsButton()
    }
}
