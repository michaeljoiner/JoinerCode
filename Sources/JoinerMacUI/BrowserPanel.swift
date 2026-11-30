import SwiftUI
import WebKit
import JoinerProtocol

struct WebViewHost: NSViewRepresentable {
    let controller: BrowserController
    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// E3 (unchanged): address field, viewport toggle, "Agent driving" badge, a real WKWebView, console strip.
/// Used when the daemon has no browser engine, so the app's web view serves the browser tools.
struct WebViewBrowserPane: View {
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    @State private var strip: Strip = .console
    @FocusState private var addressFocused: Bool
    enum Strip { case console, network }

    var body: some View {
        let browser = model.browser
        VStack(spacing: 10) {
            toolbar(browser)
            page(browser)
            consoleStrip(browser)
        }
        .padding(EdgeInsets(top: 14, leading: 16, bottom: 16, trailing: 16))
        .task {
            if !browser.hasLoaded && model.isDemo { model.loadDemoPage() }
            draft = Self.display(browser.urlString)
        }
        .onChange(of: browser.urlString) { _, new in if !addressFocused { draft = Self.display(new) } }
    }

    static func display(_ url: String) -> String {
        url.replacingOccurrences(of: "http://", with: "")
    }

    private func toolbar(_ browser: BrowserController) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                navButton("chevron.left", enabled: browser.canGoBack) { browser.goBack() }
                navButton("chevron.right", enabled: browser.canGoForward) { browser.goForward() }
                navButton("arrow.clockwise", enabled: true) { Task { await browser.reload() } }
            }
            HStack {
                TextField("Address", text: $draft, prompt: Text("Search or enter address"))
                    .textFieldStyle(.plain).font(JC.ui(JC.Size.bodySmall))
                    .focused($addressFocused)
                    .onSubmit { Task { try? await browser.open(draft) } }
                if browser.isLoading { JCSpinner(size: 10) }
            }
            .padding(.horizontal, 12).frame(height: 34).frame(minWidth: 140)
            .glassSurface(.pill, in: Capsule())

            viewportToggle(browser)

            if browser.agentDriving {
                HStack(spacing: 6) {
                    Dot(color: JC.claude, size: 6)
                    Text("Agent driving").font(JC.ui(JC.Size.label, weight: .semibold))
                }
                .foregroundStyle(JC.claudeText)
                .padding(.horizontal, 10).frame(height: 28)
                .background(Capsule().fill(JC.claude.opacity(0.2)))
                Button("Take over") { browser.agentDriving = false }
                    .buttonStyle(PillButtonStyle(height: 28, horizontal: 10))
            }
        }
    }

    private func navButton(_ symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(JC.ui(JC.Size.caption, weight: .semibold))
                .frame(width: 26, height: 28)
                .foregroundStyle(enabled ? Color.primary : Color.primary.opacity(0.3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled)
    }

    private func viewportToggle(_ browser: BrowserController) -> some View {
        JCSegmented(items: BrowserController.Viewport.allCases.map { JCSegment(value: $0, title: $0.title) },
                    selection: browser.customViewportWidth == nil ? browser.viewport : nil) { browser.viewport = $0 }
    }

    private func page(_ browser: BrowserController) -> some View {
        let width = browser.effectiveWidth
        let narrow = width != nil
        return ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(Color(hex: "#1b1c22"))
            WebViewHost(controller: browser)
                .frame(maxWidth: width ?? .infinity)
                .clipShape(RoundedRectangle(cornerRadius: narrow ? 22 : 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: narrow ? 22 : 14, style: .continuous)
                    .strokeBorder(JC.claude.opacity(browser.agentDriving ? 0.55 : 0), lineWidth: 2))
                // Shadow on a static shape behind the live web view, not on the web view itself.
                .background {
                    if narrow {
                        RoundedRectangle(cornerRadius: JC.Radius.overlay, style: .continuous).fill(Color.white)
                            .shadow(color: .black.opacity(0.4), radius: 20, y: 20)
                    }
                }
                .padding(.vertical, narrow ? 18 : 0)
            if !browser.hasLoaded {
                Text("Enter an address, or let an agent open a page.")
                    .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary).frame(maxHeight: .infinity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous))
        .frame(minHeight: 300, maxHeight: .infinity)
        .animation(.smooth(duration: 0.25), value: browser.effectiveWidth)
    }

    private func consoleStrip(_ browser: BrowserController) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                stripTab("Console", .console)
                stripTab("Network", .network)
                Spacer()
                Text("\(browser.console.filter(\.isError).count) error\(browser.console.filter(\.isError).count == 1 ? "" : "s") · \(browser.warningCount) warnings")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondaryStrong)
                Button { browser.clearLogs() } label: { Image(systemName: "trash").font(JC.ui(JC.Size.caption)) }
                    .buttonStyle(.plain).foregroundStyle(JC.secondary).help("Clear logs")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if strip == .console {
                        ForEach(browser.console.suffix(40)) { e in
                            Text(e.text).foregroundStyle(e.isError ? JC.redText : (e.isWarning ? JC.amberText : JC.secondaryStrong))
                        }
                        if browser.console.isEmpty { Text("No console output").foregroundStyle(JC.secondary) }
                    } else {
                        ForEach(browser.network.suffix(40)) { e in
                            Text("\(e.method) \(e.url) \(e.failed ? "failed" : String(e.status)) · \(e.durationMs) ms")
                                .foregroundStyle(e.isError ? JC.redText : JC.secondaryStrong)
                        }
                        if browser.network.isEmpty { Text("No requests yet").foregroundStyle(JC.secondary) }
                    }
                }
                .font(JC.mono(JC.Size.label)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 54)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(Color.black.opacity(0.35)))
    }

    private func stripTab(_ title: String, _ s: Strip) -> some View {
        Button { strip = s } label: {
            Text(title).font(JC.ui(JC.Size.label, weight: strip == s ? .semibold : .regular))
                .foregroundStyle(strip == s ? Color.primary : JC.secondaryStrong)
        }
        .buttonStyle(.plain)
    }
}

/// The Browser side panel. When joinerd runs a headless Chrome for agents it shows that browser live
/// (screencast, tabs, dev tools); otherwise it falls back to the app's own web view.
struct BrowserPanel: View {
    @Environment(AppModel.self) private var model
    @State private var stream = BrowserStreamModel()
    @State private var wide = true
    @State private var window: NSWindow?

    private var projectID: ProjectID? {
        if case .project(let id) = model.selection { return id }
        return nil
    }
    private var sessionIDs: [SessionID] { projectID.map { model.store.sessions(in: $0).map(\.id) } ?? [] }
    private var preferred: SessionID? { projectID.flatMap { model.selectedSession[$0] } }

    var body: some View {
        Group {
            switch stream.availability {
            case .unknown: Color.clear
            case .unavailable: WebViewBrowserPane()
            case .available: DaemonBrowserPane(stream: stream, wide: wide)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 860 } action: { wide = $0 }
        .background(WindowReader { window = $0 })
        .onAppear {
            stream.sendMessage = { id, text in model.send(.message(sessionID: id, text: text)) }
            if model.isDemo { stream.loadDemo() } else { startIfShown() }
        }
        .onDisappear { stream.stop() }
        .onChange(of: sessionIDs) { _, ids in stream.updateCandidates(ids, preferred: preferred) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stream.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in startIfShown() }
        // Covered or minimized: no stream and no refreshes until the window is back on screen.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard let window, note.object as? NSWindow === window else { return }
            if window.occlusionState.contains(.visible) { startIfShown() } else { stream.stop() }
        }
    }

    private func startIfShown() {
        guard !model.isDemo, NSApp.isActive, window?.occlusionState.contains(.visible) ?? true else { return }
        stream.start(candidates: sessionIDs, preferred: preferred)
    }
}

/// Browser artboard: context picker, tabs, dev server chip, viewport, driving bar, live page, dev tools.
private struct DaemonBrowserPane: View {
    @Environment(AppModel.self) private var model
    let stream: BrowserStreamModel
    let wide: Bool

    private var session: Session? { stream.context.flatMap { model.store.session($0) } }
    private var agentName: String { session?.title ?? "The agent" }
    private var contextSessions: [Session] {
        stream.contexts.compactMap { model.store.session($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if stream.context != nil { drivingBar }
            if wide {
                HStack(spacing: 0) {
                    ScreencastPage(stream: stream)
                    DevToolsStrip(stream: stream).resizablePane("browserDevTools", ideal: 300, range: 220...640)
                }
            } else {
                VStack(spacing: 0) {
                    ScreencastPage(stream: stream)
                    DevToolsStrip(stream: stream).frame(height: 190)
                }
            }
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(spacing: 8) {
            contextPicker
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(stream.tabs) { t in tabButton(t) }
                    Button { stream.newTab() } label: {
                        Image(systemName: "plus").font(JC.ui(JC.Size.caption, weight: .semibold)).frame(width: 28, height: 30)
                            .foregroundStyle(JC.secondaryStrong).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("New tab").accessibilityLabel("New tab")
                    .disabled(stream.context == nil)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The name and host when there's room, else just the green dot (both in the tooltip).
            if let p = stream.previews.first(where: \.running) {
                ViewThatFits(in: .horizontal) {
                    devServerChip(p, titled: true).fixedSize()
                    devServerChip(p, titled: false).fixedSize()
                }
            }
            viewportToggle
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var contextPicker: some View {
        Menu {
            ForEach(contextSessions) { s in
                Button { stream.select(context: s.id) } label: { Text(model.displayTitle(s)) }
            }
            if contextSessions.isEmpty { Text("No agent has opened a browser") }
        } label: {
            HStack(spacing: 6) {
                Dot(color: session?.state.color ?? JC.idle, size: 7)
                Text(session?.title ?? "No browser open")
                    .font(JC.ui(JC.Size.small)).lineLimit(1)
            }
            .padding(.horizontal, 11).frame(height: 28)
            .glassSurface(.pill, cornerRadius: JC.Radius.row)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("Agent browser")
    }

    private func tabButton(_ t: BrowserTabsReply.Tab) -> some View {
        let on = stream.tab == t.id
        return Button { stream.selectTab(t.id) } label: {
            Text(t.title.isEmpty || t.title == t.url ? WebViewBrowserPane.display(t.url) : t.title)
                .font(JC.ui(JC.Size.small, weight: .medium)).lineLimit(1)
                .foregroundStyle(on ? Color.primary : JC.secondaryStrong)
                .padding(.horizontal, 12).frame(height: 30)
                .background { if on { RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.selected) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(t.url)
    }

    private func devServerChip(_ p: BrowserStreamModel.Preview, titled: Bool) -> some View {
        let host = p.url.flatMap { URL(string: $0) }.map { u in (u.host ?? "localhost") + (u.port.map { ":\($0)" } ?? "") } ?? ""
        return HStack(spacing: 5) {
            if titled { Text("\(p.name) · \(host)").font(JC.ui(JC.Size.small)).lineLimit(1) }
            Dot(color: JC.green, size: 6)
        }
        .foregroundStyle(JC.greenText)
        .padding(.horizontal, 10).frame(height: 28)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.green.opacity(0.12)))
        .help("Dev server running: \(p.name) · \(host)")
    }

    private var viewportToggle: some View {
        // Icons keep the toolbar from truncating in a narrow panel; the name is in the tooltip.
        JCSegmented(items: BrowserStreamModel.Device.allCases.map { d in
            JCSegment(value: d, symbol: d == .desktop ? "desktopcomputer" : (d == .iphone ? "iphone" : "candybarphone"), help: d.rawValue)
        }, selection: stream.device) { stream.setDevice($0) }
        .accessibilityLabel("Viewport")
    }

    // MARK: Driving bar

    @ViewBuilder
    private var drivingBar: some View {
        if stream.takeOver || stream.paused || session?.state == .working {
            HStack(spacing: 10) {
                Text(barText).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.blueText).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(stream.paused ? "Resume agent" : "Pause agent") { stream.setPaused(!stream.paused) }
                    .buttonStyle(RectButtonStyle(height: 28, radius: JC.Radius.row))
                Button(stream.takeOver ? "Give back" : "Take over") { stream.setTakeOver(!stream.takeOver) }
                    .buttonStyle(RectButtonStyle(kind: .primary, height: 28, radius: JC.Radius.row))
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(JC.blue.opacity(0.08))
        }
    }

    private var barText: String {
        if stream.takeOver { return "You are driving. \(agentName) was told to wait until you give control back." }
        if stream.paused { return "\(agentName) was asked to pause browser actions." }
        return "\(agentName) is driving. It sees the page as a list of elements (e1, e2…) and reads screenshots only for layout."
    }
}

/// The live page. Its own view so a new screencast frame (up to 30 a second) re-renders only this,
/// not the pane's toolbars, driving bar and dev tools.
private struct ScreencastPage: View {
    let stream: BrowserStreamModel
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let mobile = stream.device != .desktop
        let shape = RoundedRectangle(cornerRadius: mobile ? 26 : 12, style: .continuous)
        return ZStack {
            RadialGradient(colors: [Color.white.opacity(0.04), .clear], center: .init(x: 0.5, y: 0.3), startRadius: 0, endRadius: 360)
            if let frame = stream.frame {
                // Sized to the frame's shape, so the shadow can sit on a static shape behind the live
                // layer instead of being recomputed from every frame.
                BrowserScreencastView(frame: frame, takeOver: stream.takeOver) { stream.forward($0) }
                    .aspectRatio(CGSize(width: frame.width, height: frame.height), contentMode: .fit)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(JC.blue.opacity(stream.takeOver ? 0.7 : 0), lineWidth: 2))
                    .background(shape.fill(Color.black).shadow(color: .black.opacity(mobile ? 0.5 : 0.25), radius: mobile ? 25 : 12, y: mobile ? 20 : 6))
                    .padding(22)
                    .accessibilityLabel("Agent browser page")
            } else {
                Text(stream.context == nil ? "No agent has opened a browser yet. It starts when one calls browser_open." : "Waiting for the first frame.")
                    .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary).multilineTextAlignment(.center).padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            // The page area inside the 22 pt padding, in pixels.
            stream.setViewPixels(CGSize(width: max(0, size.width - 44) * displayScale, height: max(0, size.height - 44) * displayScale))
        }
    }
}

/// Console (errors first) and Network from the selected agent's browser, and the agent's steps.
private struct DevToolsStrip: View {
    let stream: BrowserStreamModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(BrowserStreamModel.Tools.allCases, id: \.self) { t in
                    let on = stream.tools == t
                    Button { stream.tools = t } label: {
                        HStack(spacing: 4) {
                            Text(t.rawValue)
                            if t == .console, stream.errorCount > 0 { Text("\(stream.errorCount)").foregroundStyle(JC.redText) }
                        }
                        .font(JC.ui(JC.Size.small, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.primary : JC.secondaryStrong)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background { if on { RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.selected) } }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 10)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    let rows = stream.tools == .console ? stream.consoleRows : stream.networkRows
                    ForEach(rows) { r in
                        Text(r.text).foregroundStyle(color(r.level)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if rows.isEmpty {
                        Text(stream.tools == .console ? "No console output" : "No requests yet").foregroundStyle(JC.secondary)
                    }
                    if !stream.agentSteps.isEmpty {
                        SectionLabel("Agent steps").padding(.top, 10)
                        ForEach(Array(stream.agentSteps.enumerated()), id: \.offset) { _, s in
                            Text(s).foregroundStyle(JC.secondaryStrong)
                        }
                    }
                }
                .font(JC.mono(JC.Size.label)).lineSpacing(3)
                .padding(.horizontal, 14).padding(.vertical, 12)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func color(_ l: BrowserStreamModel.LogRow.Level) -> Color {
        switch l { case .error: JC.redText; case .warn: JC.amberText; case .info: JC.secondaryStrong }
    }
}


enum DemoPage {
    static let baseURL = URL(string: "http://localhost:3000/contact")
    static let html = #"""
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Studio · Contact</title>
    <style>
    *{box-sizing:border-box}body{margin:0;background:#fbfaf7;color:#1c1c1e;font:14px -apple-system,BlinkMacSystemFont,sans-serif}
    header{padding:14px 18px;display:flex;justify-content:space-between;align-items:center;border-bottom:1px solid #ecebe6}
    header b{font-size:14px}.burger{width:18px;height:2px;background:#1c1c1e;box-shadow:0 5px 0 #1c1c1e,0 -5px 0 #1c1c1e}
    main{padding:20px 18px;display:flex;flex-direction:column;gap:12px;max-width:520px;margin:0 auto}
    h1{font-size:20px;margin:0 0 4px}label{display:flex;flex-direction:column;gap:4px;font-size:11px;color:#48484a}
    input,textarea{height:34px;border-radius:8px;border:1px solid #c7c7cc;background:#fff;padding:0 10px;font:inherit;font-size:13px}
    textarea{height:70px;padding:8px 10px}input.bad{border:1.5px solid #c9302c}.err{color:#b3261e}
    button{height:40px;border:0;border-radius:10px;background:#1c1c1e;color:#fff;font-size:13px;font-weight:600}
    </style></head><body>
    <header><b>Studio</b><span class="burger"></span></header>
    <main><h1>Get in touch</h1>
    <label>Name<input name="name" aria-label="Name"></label>
    <label>Email<input name="email" class="bad" aria-label="Email"><span class="err">Enter a valid email</span></label>
    <label>Message<textarea name="message" aria-label="Message"></textarea></label>
    <button id="send">Send</button></main>
    <script>
    console.log('[HMR] Updated ContactForm.tsx');
    console.error('POST /api/contact 422 (Unprocessable Content)');
    document.getElementById('send').addEventListener('click',function(){console.warn('Send clicked');});
    </script></body></html>
    """#
}
