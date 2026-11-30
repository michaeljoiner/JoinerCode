import Foundation

/// Tool-call surface for the browser engine. The daemon's tool router forwards `browser_*` and
/// `preview_*` calls here; arguments arrive as the raw JSON object the agent sent.
extension BrowserEngine {
    public static let toolNames: Set<String> = [
        "browser_open", "browser_reload", "browser_click", "browser_fill", "browser_press", "browser_scroll",
        "browser_screenshot", "browser_snapshot", "browser_console", "browser_network", "browser_eval", "browser_viewport",
        "browser_wait_for", "browser_tabs", "browser_hover", "browser_select", "browser_upload", "browser_emulate",
        "browser_trace", "browser_cookies", "browser_pdf",
        "preview_list", "preview_start", "preview_stop", "preview_logs", "preview_verify",
    ]

    /// Runs a tool. Calls from an agent are also recorded as steps for the app's browser pane; the pane's
    /// own calls (refreshing console, network, tabs) pass `_viewer: true` and are not.
    public func call(name: String, args: JSONObject, session: String?, projectRoot: String?) async -> BrowserToolResult {
        let viewer = args.bool("_viewer") == true
        if !viewer, name.hasPrefix("browser_") || name == "preview_verify", let ctx = existingContext(session: session), await ctx.userDriving {
            return .fail("The user is driving this browser in JoinerCode right now. Wait for them to give it back, then try again.")
        }
        let result = await run(name: name, args: args, session: session, projectRoot: projectRoot)
        if !viewer, name.hasPrefix("browser_") || name == "preview_verify",
           let ctx = existingContext(session: session) {
            let first = result.blocks.lazy.compactMap { if case .text(let t) = $0 { return t } else { return nil } }.first
            await ctx.recordStep(Self.stepSummary(name: name, args: args, ok: result.ok, message: first))
        }
        // The pane shows its own calls' text as is; agents get page text fenced off as untrusted.
        return viewer ? result : Self.fenced(name: name, result)
    }

    /// Tools whose results never carry page text.
    static let pageFreeTools: Set<String> = ["browser_screenshot", "browser_trace", "browser_emulate", "browser_viewport", "browser_pdf"]

    /// True when `name`'s result can hold text from a page: titles, URLs, dialog and console text,
    /// network entries, snapshots, element descriptions in errors.
    static func carriesPageText(_ name: String, ok: Bool) -> Bool {
        if name == "preview_verify" { return true }
        guard name.hasPrefix("browser_") else { return false }
        return !ok || !pageFreeTools.contains(name)
    }

    /// All text of a page-derived result in one untrusted block with a fresh nonce; images stay as they are.
    static func fenced(name: String, _ r: BrowserToolResult, nonce: String = Untrusted.nonce()) -> BrowserToolResult {
        guard carriesPageText(name, ok: r.ok) else { return r }
        let texts = r.blocks.compactMap { if case .text(let t) = $0 { t } else { nil } }
        guard !texts.isEmpty else { return r }
        let images = r.blocks.filter { if case .image = $0 { true } else { false } }
        return BrowserToolResult(ok: r.ok, blocks: [.text(Untrusted.wrap(texts.joined(separator: "\n"), nonce: nonce))] + images,
                                 structuredJSON: r.structuredJSON)
    }

    private func run(name: String, args: JSONObject, session: String?, projectRoot: String?) async -> BrowserToolResult {
        do {
            if name.hasPrefix("preview_") { return try await preview(name: name, args: args, session: session, projectRoot: projectRoot) }
            return try await browser(name: name, args: args, session: session)
        } catch let e as BrowserError {
            return .fail(e.message)
        } catch let e as CDPError {
            return .fail(e.description)
        } catch let e as ChromeError {
            return .fail(e.description)
        } catch let e as PreviewError {
            return .fail(e.description)
        } catch is CancellationError {
            return .fail("Cancelled.")
        } catch {
            return .fail("\(name) failed: \(error)")
        }
    }

    // MARK: agent steps

    /// One line for the pane's "Agent steps": the tool, its target or main argument, and failures.
    /// `browser_fill e3 "Sam"`, `browser_open localhost:3000/contact`, `browser_click Send (failed: ...)`.
    public static func stepSummary(name: String, args a: JSONObject, ok: Bool, message: String?) -> String {
        func clip(_ s: String, _ n: Int) -> String {
            let one = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            return one.count > n ? String(one.prefix(n)) + "…" : one
        }
        func s(_ k: String) -> String? { a.string(k).flatMap { $0.isEmpty ? nil : $0 } }
        var parts = [name]
        if let action = s("action") { parts.append(action) }
        if let url = s("url") {
            var u = url
            for p in ["https://", "http://"] where u.hasPrefix(p) { u.removeFirst(p.count) }
            parts.append(clip(u, 60))
        }
        if let ref = s("ref") { parts.append(ref) } else if let sel = s("selector") { parts.append(clip(sel, 40)) }
        else if let text = s("text") { parts.append("\"\(clip(text, 30))\"") } else if let label = s("label") { parts.append("\"\(clip(label, 30))\"") }
        if let v = a.string("value") { parts.append("\"\(clip(v, 30))\"") }
        if let key = s("key") { parts.append(key) }
        if let dir = s("direction") { parts.append(dir) }
        if let device = s("device") { parts.append(device) }
        if let expr = s("expression") { parts.append(clip(expr, 40)) }
        if let tab = a.int("tabId") ?? a.int("tab") { parts.append("tab \(tab)") }
        var line = parts.joined(separator: " ")
        if !ok { line += " (failed" + (message.map { ": " + clip($0, 60) } ?? "") + ")" }
        return line
    }

    // MARK: argument helpers

    private func str(_ a: JSONObject, _ keys: String...) -> String? {
        for k in keys { if let s = a.string(k), !s.isEmpty { return s } }
        return nil
    }
    private func int(_ a: JSONObject, _ keys: String...) -> Int? {
        for k in keys { if let n = a.int(k) { return n } }
        return nil
    }
    private func flag(_ a: JSONObject, _ keys: String...) -> Bool {
        for k in keys { if let b = a.bool(k) { return b } }
        return false
    }
    private func target(_ a: JSONObject) -> ElementTarget {
        ElementTarget(ref: str(a, "ref"), selector: str(a, "selector"), text: str(a, "text"), label: str(a, "label"))
    }

    // MARK: browser tools

    private func browser(name: String, args a: JSONObject, session: String?) async throws -> BrowserToolResult {
        guard Self.toolNames.contains(name) else { return .fail("Unknown tool: \(name)") }
        if name == "browser_tabs", str(a, "action") == "close_profile" {
            await closeProfile()
            return BrowserToolResult(ok: true, blocks: [.text("Closed the persistent profile browser.")], structuredJSON: Self.tabsJSON([]))
        }
        if name == "browser_tabs", str(a, "action") == "user_driving" {
            // The app's pane only (a `_viewer` call): the user took over or gave back the browser.
            guard a.bool("_viewer") == true else { throw BrowserError("action must be list, new, select, close, memory, close_all or close_profile.") }
            let on = a.bool("driving") ?? true
            try await setUserDriving(contextID: existingContext(session: session)?.id ?? (session ?? "default"), on)
            return .text(on ? "The user is driving." : "The agent may use the browser again.")
        }
        let ctx = try await context(session: session, profile: str(a, "profile"))
        var prefix: [String] = []
        if let n = await ctx.takeNote() { prefix.append(n) }
        if let origins = str(a, "allow_origin", "allowOrigin") {
            let list = origins.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
            if try await grant(list, to: ctx, session: session) {
                prefix.append("Allowed origins in this browser: " + (await ctx.grantedOrigins).joined(separator: ", ") + ".")
            }
        }
        let tab = int(a, "tab", "tabId")
        var blocks: [BrowserBlock]

        switch name {
        case "browser_open":
            guard let url = str(a, "url") else { throw BrowserError("Missing required argument 'url'.") }
            blocks = [.text(try await ctx.open(url: url, inNewTab: flag(a, "newTab"), tabID: tab))]
        case "browser_reload":
            blocks = [.text(try await ctx.reload(tabID: tab))]
        case "browser_click":
            blocks = [.text(try await ctx.click(tabID: tab, target: target(a), doubleClick: flag(a, "double")))]
        case "browser_hover":
            blocks = [.text(try await ctx.hover(tabID: tab, target: target(a)))]
        case "browser_fill":
            guard let value = a.string("value") else { throw BrowserError("Missing required argument 'value'.") }
            blocks = [.text(try await ctx.fill(tabID: tab, target: target(a), value: value, submit: flag(a, "submit")))]
        case "browser_select":
            blocks = [.text(try await ctx.select(tabID: tab, target: target(a), value: a.string("value"), label: str(a, "option", "label")))]
        case "browser_press":
            guard let key = str(a, "key") else { throw BrowserError("Missing required argument 'key'.") }
            blocks = [.text(try await ctx.press(tabID: tab, key: key, target: str(a, "ref") == nil ? nil : target(a)))]
        case "browser_scroll":
            blocks = [.text(try await ctx.scroll(tabID: tab, direction: str(a, "direction"), amount: int(a, "amount"), ref: str(a, "ref")))]
        case "browser_upload":
            blocks = [.text(try await ctx.upload(tabID: tab, target: target(a), paths: a.stringArray("paths")))]
        case "browser_screenshot":
            let t: ElementTarget? = target(a).isEmpty ? nil : target(a)
            blocks = try await ctx.screenshot(tabID: tab, fullPage: flag(a, "fullPage", "full_page"), target: t,
                                              maxWidth: min(max(int(a, "maxWidth", "max_width") ?? 1280, 200), 3000),
                                              ifChanged: flag(a, "ifChanged", "if_changed"))
        case "browser_snapshot":
            // The older `selector` argument scopes the snapshot; `ref` scopes it by ref.
            var scope = ElementTarget(ref: str(a, "ref"), selector: str(a, "selector"))
            if scope.isEmpty { scope = ElementTarget() }
            let full = str(a, "detail")?.lowercased() == "full"
            let cap = int(a, "maxChars", "max_chars") ?? SnapshotOptions.defaultMaxChars(full: full)
            blocks = [.text(try await ctx.snapshot(tabID: tab, interactiveOnly: flag(a, "interactiveOnly", "interactive_only"), target: scope,
                                                   maxChars: min(max(cap, 500), 100_000), delta: flag(a, "delta"), full: full))]
        case "browser_console":
            blocks = [.text(try await ctx.consoleText(tabID: tab, minLevel: str(a, "level"), maxLines: int(a, "maxLines") ?? 100, clear: flag(a, "clear")))]
        case "browser_network":
            blocks = [.text(try await ctx.networkText(tabID: tab, urlContains: str(a, "urlContains"), failedOnly: flag(a, "failedOnly"),
                                                      includeBodies: flag(a, "includeBodies"), maxEntries: int(a, "maxEntries") ?? 50, clear: flag(a, "clear")))]
        case "browser_eval":
            guard let expr = a.string("expression") else { throw BrowserError("Missing required argument 'expression'.") }
            blocks = [.text(try await ctx.evaluate(tabID: tab, expression: expr))]
        case "browser_viewport":
            if let p = str(a, "preset") {
                guard let d = DevicePreset.named(p) else { throw BrowserError("Unknown preset \(p). Use phone, tablet or desktop.") }
                blocks = [.text(try await ctx.emulate(device: d.name, width: nil, height: nil, colorScheme: nil, network: nil, reset: false))]
            } else if let w = int(a, "width") {
                blocks = [.text(try await ctx.emulate(device: nil, width: w, height: int(a, "height") ?? 800, colorScheme: nil, network: nil, reset: false))]
            } else { throw BrowserError("Give a preset or a width and height.") }
        case "browser_emulate":
            blocks = [.text(try await ctx.emulate(device: str(a, "device"), width: int(a, "width"), height: int(a, "height"),
                                                  colorScheme: str(a, "colorScheme", "color_scheme"), network: str(a, "network"),
                                                  reset: flag(a, "reset")))]
        case "browser_wait_for":
            blocks = [.text(try await ctx.waitFor(tabID: tab, text: str(a, "text"), textGone: str(a, "textGone"), selector: str(a, "selector"),
                                                  urlContains: str(a, "url"), networkIdle: flag(a, "networkIdle"),
                                                  timeoutSeconds: int(a, "timeoutSeconds", "timeout") ?? 15))]
        case "browser_tabs":
            let text = try await tabsAction(ctx, a, tab: tab, contextID: ctx.id)
            // close_all disposed the context, so its tab list is empty.
            let list = str(a, "action") == "close_all" ? [] : await ctx.tabList()
            if !prefix.isEmpty { return BrowserToolResult(ok: true, blocks: [.text(prefix.joined(separator: "\n")), .text(text)], structuredJSON: Self.tabsJSON(list)) }
            return BrowserToolResult(ok: true, blocks: [.text(text)], structuredJSON: Self.tabsJSON(list))
        case "browser_trace":
            switch str(a, "action") {
            case "start": blocks = [.text(try await ctx.traceStart())]
            case "stop": blocks = [.text(try await ctx.traceStop())]
            default: throw BrowserError("action must be start or stop.")
            }
        case "browser_cookies":
            switch str(a, "action") ?? "get" {
            case "get": blocks = [.text(try await ctx.cookies(clear: false, includeValues: flag(a, "includeValues")))]
            case "clear": blocks = [.text(try await ctx.cookies(clear: true, includeValues: false))]
            default: throw BrowserError("action must be get or clear.")
            }
        case "browser_pdf":
            let path = str(a, "path") ?? NSTemporaryDirectory() + "joinercode-browser/page-\(Int(Date().timeIntervalSince1970)).pdf"
            blocks = [.text(try await ctx.pdf(tabID: tab, path: path))]
        default:
            return .fail("Unknown tool: \(name)")
        }
        if !prefix.isEmpty { blocks.insert(.text(prefix.joined(separator: "\n")), at: 0) }
        return BrowserToolResult(ok: true, blocks: blocks)
    }

    /// Applies an agent's `allow_origin`. An agent can't widen its own allowlist: `*`, `file://` and
    /// non-web schemes are refused outright, and any origin not already allowed needs the user's yes
    /// through the origin approver. Returns true when something new was allowed.
    func grant(_ list: [String], to ctx: BrowserContext, session: String?) async throws -> Bool {
        for o in list { if let why = OriginAllowlist.agentGrantRefusal(o) { throw BrowserError(why) } }
        // The user approves the origins exactly as they will be matched, not the agent's spelling.
        var fresh: [String] = []
        for o in list.map(OriginAllowlist.normalize) where await !ctx.covers(o) && !fresh.contains(o) { fresh.append(o) }
        guard !fresh.isEmpty else { return false }
        let names = fresh.joined(separator: ", ")
        guard hasOriginApprover else {
            throw BrowserError("Agents can't widen their own browser allowlist, so \(names) stays blocked. If the task needs it, ask the user with ask_user; only they can allow a new origin.")
        }
        guard await approveOrigins(session: session, fresh) else {
            throw BrowserError("The user did not allow \(names). Continue without it.")
        }
        await ctx.allow(fresh)
        return true
    }

    /// `browser_tabs` structured result: `{"tabs": [{"id", "url", "title", "active"}]}`.
    static func tabsJSON(_ list: [(id: Int, url: String, title: String, active: Bool)]) -> String? {
        let tabs: [[String: Any]] = list.map { ["id": $0.id, "url": $0.url, "title": $0.title, "active": $0.active] }
        guard let d = try? JSONSerialization.data(withJSONObject: ["tabs": tabs], options: [.sortedKeys]) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    private func tabsAction(_ ctx: BrowserContext, _ a: JSONObject, tab: Int?, contextID: String) async throws -> String {
        switch str(a, "action") ?? "list" {
        case "list": return await ctx.tabsText()
        case "new":
            let id = try await ctx.newTab(url: str(a, "url"))
            return "Opened tab \(id).\n" + (await ctx.tabsText())
        case "select":
            guard let t = tab else { throw BrowserError("Give tabId.") }
            try await ctx.selectTab(t)
            return await ctx.tabsText()
        case "close":
            guard let t = tab else { throw BrowserError("Give tabId.") }
            try await ctx.closeTab(t)
            return await ctx.tabsText()
        case "memory": return await memoryReport()
        case "close_all":
            await closeContext(contextID)
            return "Closed this agent's browser context and all its tabs."
        default: throw BrowserError("action must be list, new, select, close, memory, close_all or close_profile.")
        }
    }

    // MARK: preview tools

    private func preview(name: String, args a: JSONObject, session: String?, projectRoot: String?) async throws -> BrowserToolResult {
        let ws = projectRoot ?? FileManager.default.currentDirectoryPath
        let mgr = DevServerManager.shared
        switch name {
        case "preview_list":
            let items = await mgr.list(workspace: ws)
            if items.isEmpty { return .text(PreviewError.noConfig(ws).description) }
            return .text(items.map {
                "\($0.name): " + ($0.running ? "running at \($0.url?.absoluteString ?? "?")" : "stopped") + " (\($0.command)\($0.detected ? ", auto-detected" : ""))"
            }.joined(separator: "\n"))
        case "preview_start":
            let s = try await mgr.start(workspace: ws, name: str(a, "name"), owner: session)
            if let u = s.url { await allowOrigin(u.absoluteString, session: session) }
            return .text("Preview \(s.name) is running at \(s.url?.absoluteString ?? "?"). Open it with browser_open or check it with preview_verify.")
        case "preview_stop":
            guard let n = str(a, "name") else { throw BrowserError("Missing required argument 'name'.") }
            try await mgr.stop(workspace: ws, name: n)
            return .text("Stopped preview \(n).")
        case "preview_logs":
            guard let n = str(a, "name") else { throw BrowserError("Missing required argument 'name'.") }
            let out = try await mgr.logs(workspace: ws, name: n, tail: int(a, "tail") ?? 80)
            return .text(out.isEmpty ? "(no output yet)" : out)
        case "preview_verify":
            let s = try await mgr.start(workspace: ws, name: str(a, "name"), owner: session)
            guard let url = s.url else { throw BrowserError("The preview has no URL.") }
            await allowOrigin(url.absoluteString, session: session)
            let ctx = try await context(session: session, profile: str(a, "profile"))
            await ctx.addDefaultOrigin(url.absoluteString)
            let tab = try await ctx.newTab()
            let console: String, net: String, shot: [BrowserBlock], info: (id: Int, url: String, title: String)
            do {
                _ = try await ctx.open(url: url.absoluteString, inNewTab: false, tabID: tab)
                console = try await ctx.consoleText(tabID: tab, minLevel: "error", maxLines: 20, clear: false)
                net = try await ctx.networkText(tabID: tab, urlContains: nil, failedOnly: true, includeBodies: false, maxEntries: 20, clear: false)
                shot = try await ctx.screenshot(tabID: tab, fullPage: false, target: nil, maxWidth: 800, ifChanged: false)
                info = try await ctx.tabInfo(tabID: tab)
            } catch {
                try? await ctx.closeTab(tab)
                throw error
            }
            // A verify loop would otherwise pile up one tab (and renderer) per call.
            try? await ctx.closeTab(tab)
            var text = "Verified \(info.url)" + (info.title.isEmpty ? "" : " \"\(info.title.prefix(80))\"") + " (the tab is closed again).\n"
            text += "Console errors: " + (console == "No console messages." ? "none" : "\n" + console) + "\n"
            text += "Failed requests: " + (net == "No matching network requests." ? "none" : "\n" + net)
            return BrowserToolResult(ok: true, blocks: [.text(text)] + shot)
        default:
            return .fail("Unknown tool: \(name)")
        }
    }
}
