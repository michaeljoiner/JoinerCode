import Foundation
import Synchronization

/// One record of a tab's screencast: a JPEG frame, or a small JSON notice (`{"changed":["console"]}`,
/// see `ScreencastNotice`) telling the app's browser pane what to refetch. Call `ack` once the record
/// has been written to the viewer: Chrome keeps only a couple of unacknowledged frames in flight, so a
/// late ack stops it encoding frames a backed-up viewer would drop. Every record must be acked exactly
/// once (extra calls are ignored).
public typealias ScreencastItem = (data: Data, ack: @Sendable () -> Void)

/// What changed in a screencast tab's context, pushed on the screencast stream so the app's pane
/// refetches only then instead of polling. Kinds: "tabs" (list, urls, titles), "console", "network".
public enum ScreencastNotice {
    /// Notices start with `{`, never a JPEG's 0xFF 0xD8.
    public static func isNotice(_ data: Data) -> Bool { data.first == UInt8(ascii: "{") }

    public static func encode(_ kinds: Set<String>) -> Data {
        let list = kinds.sorted().map { "\"\($0)\"" }.joined(separator: ",")
        return Data("{\"changed\":[\(list)]}".utf8)
    }

    /// A notice that also carries the context's recent agent steps (oldest first, the whole list each
    /// time, so a viewer just replaces what it shows). Older panes read only `changed` and ignore it.
    public static func encode(_ kinds: Set<String>, steps: [String]) -> Data {
        let obj: [String: Any] = ["changed": kinds.sorted(), "steps": steps]
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return encode(kinds) }
        return d
    }

    /// The steps in a notice, nil when it carries none.
    public static func steps(_ data: Data) -> [String]? {
        guard isNotice(data), let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return obj["steps"] as? [String]
    }

    public static func decode(_ data: Data) -> Set<String>? {
        guard isNotice(data), let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let kinds = obj["changed"] as? [String] else { return nil }
        return Set(kinds)
    }
}

/// Runs its action the first time `fire` is called.
final class AckOnce: Sendable {
    private let fired = Atomic<Bool>(false)
    private let action: @Sendable () -> Void
    init(_ action: @escaping @Sendable () -> Void) { self.action = action }
    @Sendable func fire() {
        if !fired.exchange(true, ordering: .acquiringAndReleasing) { action() }
    }
}

/// One tab's state. Only the owning BrowserContext touches it.
final class Tab {
    let id: Int
    let targetId: String
    let sessionId: String
    var url = "about:blank"
    var title = ""
    var loaded = false
    var navCount = 0
    /// Main-frame navigations that started (a click on a link), counted before they commit.
    var navStarts = 0
    var mainFrameId: String?
    var loaderId: String?
    var inflight = Set<String>()
    var activity = 0
    var console = Ring<ConsoleEntry>(limit: 200)
    var consoleSeq = 0
    var netOrder: [String] = []
    var net: [String: NetworkEntry] = [:]
    var refs = RefTable()
    var lastSnapshot: [String]?
    var lastShotHash: UInt64?
    var notes: [String] = []
    var blockedOrigins = Set<String>()
    let waiters = ContinuationBox<Void>()
    var screencast: AsyncStream<ScreencastItem>.Continuation?
    /// Bumped per screencast, so tearing down an old viewer can't stop the new one.
    var screencastGen = 0
    /// Viewport in CSS pixels from the last screencast frame's metadata.
    var viewport: (w: Double, h: Double)?
    /// Change kinds not yet sent to this tab's screencast viewer.
    var pendingNotice = Set<String>()

    init(id: Int, targetId: String, sessionId: String) {
        self.id = id; self.targetId = targetId; self.sessionId = sessionId
    }

    func addNetwork(_ e: NetworkEntry) {
        if net[e.id] == nil { netOrder.append(e.id) }
        net[e.id] = e
        if netOrder.count > 200 {
            for old in netOrder.prefix(netOrder.count - 200) { net.removeValue(forKey: old) }
            netOrder.removeFirst(netOrder.count - 200)
        }
    }
}

struct ActionMark {
    var consoleSeq: Int
    var navCount: Int
    var navStarts: Int
}

/// One `browser_trace` run: the tab session it records, its completion, and its auto-stop.
/// Only the owning BrowserContext touches its fields.
final class TraceRun: @unchecked Sendable {
    let sessionId: String
    let done = ContinuationBox<String?>(oneShot: true)
    var ended = false
    var stream: String?
    var autoStop: Task<Void, Never>?
    init(sessionId: String) { self.sessionId = sessionId }
}

/// One agent's isolated browser state: a CDP browser context with its own cookies and storage,
/// several tabs, log buffers, an origin allowlist and emulation settings.
public actor BrowserContext {
    public nonisolated let id: String
    let conn: CDPConnection
    let browserContextId: String?
    private var allowlist: OriginAllowlist
    private var emulation = EmulationState()
    private var tabs: [Int: Tab] = [:]
    private var tabOrder: [Int] = []
    private var activeTabID: Int?
    private var nextTabID = 1
    private var sessionToTab: [String: Int] = [:]
    private var targetToTab: [String: Int] = [:]
    private var pump: Task<Void, Never>?
    /// This context's subscription on the shared connection; its tabs' sessions are routed to it.
    private var subscription: UUID?
    private var noticeFlush: Task<Void, Never>?
    private var dead = false
    /// What agents did in this context recently (tool calls, newest last), for the app's "Agent steps".
    private var steps = Ring<String>(limit: 30)
    private var trace: TraceRun?
    /// Bumped by every emulation change (the pane's cached viewport size is stale after it).
    public private(set) var emulationRevision = 0
    /// The user is driving this browser from the app's pane; agent calls fail fast meanwhile.
    public private(set) var userDriving = false
    private var userDrivingExpiry: Task<Void, Never>?
    /// Shown once on the next tool result (for example "the browser was restarted").
    public var pendingNote: String?

    public var isDead: Bool { dead }
    public func setNote(_ s: String) { pendingNote = s }
    func takeNote() -> String? { defer { pendingNote = nil }; return pendingNote }

    private init(id: String, conn: CDPConnection, browserContextId: String?, allowlist: OriginAllowlist) {
        self.id = id; self.conn = conn; self.browserContextId = browserContextId; self.allowlist = allowlist
    }

    /// `persistent` uses the profile's default browser context (cookies survive restarts).
    public static func create(id: String, connection: CDPConnection, persistent: Bool,
                              allowlist: OriginAllowlist) async throws -> BrowserContext {
        var bcid: String?
        if !persistent {
            bcid = try await connection.send("Target.createBrowserContext", ["disposeOnDetach": false]).string("browserContextId")
        }
        let ctx = BrowserContext(id: id, conn: connection, browserContextId: bcid, allowlist: allowlist)
        await ctx.startPump()
        _ = try? await connection.send("Target.setDiscoverTargets", ["discover": true])
        return ctx
    }

    private func startPump() async {
        let (sub, events) = await conn.routedEvents()
        subscription = sub
        pump = Task { [weak self] in
            for await e in events { await self?.handle(e) }
            await self?.markDead()
        }
    }

    private func markDead() {
        dead = true
        for (_, t) in tabs { t.screencast?.finish(); wake(t) }
    }

    // MARK: allowlist

    public func allow(_ origins: [String]) {
        for o in origins { allowlist.add(o, granted: true) }
    }
    public func addDefaultOrigin(_ origin: String) { allowlist.add(origin) }
    public var grantedOrigins: [String] { allowlist.granted }
    /// True when allowing `pattern` would change nothing.
    public func covers(_ pattern: String) -> Bool { allowlist.covers(pattern) }

    // MARK: user driving

    public func setUserDriving(_ on: Bool, limit: Duration = .seconds(600)) {
        userDrivingExpiry?.cancel()
        userDrivingExpiry = nil
        userDriving = on
        guard on else { return }
        userDrivingExpiry = Task { [weak self] in
            try? await Task.sleep(for: limit)
            if Task.isCancelled { return }
            await self?.setUserDriving(false)
        }
    }

    // MARK: tabs

    public func tabIDs() -> [Int] { tabOrder }

    @discardableResult
    public func newTab(url: String? = nil) async throws -> Int {
        var params: JSONObject = ["url": "about:blank"]
        if let browserContextId { params.dict["browserContextId"] = browserContextId }
        let created = try await conn.send("Target.createTarget", params)
        guard let targetId = created.string("targetId") else { throw BrowserError("The browser did not create a tab.") }
        let tab = try await attach(targetId: targetId)
        activeTabID = tab.id
        if let url { _ = try await navigate(tab, to: url) }
        return tab.id
    }

    private func attach(targetId: String) async throws -> Tab {
        let a = try await conn.send("Target.attachToTarget", ["targetId": targetId, "flatten": true])
        guard let sid = a.string("sessionId") else { throw BrowserError("Could not attach to the tab.") }
        if let subscription { conn.route(session: sid, to: subscription) }
        let tab = Tab(id: nextTabID, targetId: targetId, sessionId: sid)
        nextTabID += 1
        tabs[tab.id] = tab
        tabOrder.append(tab.id)
        sessionToTab[sid] = tab.id
        targetToTab[targetId] = tab.id
        noteChange("tabs")
        do {
            for m in ["Page.enable", "Runtime.enable", "Network.enable", "Log.enable", "DOM.enable"] {
                _ = try await conn.send(m, sessionId: sid)
            }
            _ = try await conn.send("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], sessionId: sid)
            _ = try await conn.send("Fetch.enable", ["patterns": [["urlPattern": "*", "requestStage": "Request"]]], sessionId: sid)
            try await applyEmulation(tab)
        } catch {
            removeTab(tab.id)
            throw error
        }
        return tab
    }

    private func removeTab(_ id: Int) {
        guard let t = tabs.removeValue(forKey: id) else { return }
        tabOrder.removeAll { $0 == id }
        for (sid, tid) in sessionToTab where tid == id { conn.unroute(session: sid) }
        sessionToTab = sessionToTab.filter { $0.value != id }
        targetToTab.removeValue(forKey: t.targetId)
        t.screencast?.finish()
        if activeTabID == id { activeTabID = tabOrder.last }
        noteChange("tabs")
        wake(t)
    }

    /// Tabs whose page lives in a session (for tests and the pane).
    func tabID(forSession sid: String) -> Int? { sessionToTab[sid] }

    /// True while a viewer's screencast is attached to the tab (for tests).
    func screencastActive(tabID: Int) -> Bool { tabs[tabID]?.screencast != nil }

    public func selectTab(_ id: Int) throws {
        guard tabs[id] != nil else { throw BrowserError("No tab \(id). Use browser_tabs to list tabs.") }
        if activeTabID != id { activeTabID = id; noteChange("tabs") }
    }

    public func closeTab(_ id: Int) async throws {
        guard let t = tabs[id] else { throw BrowserError("No tab \(id).") }
        _ = try? await conn.send("Target.closeTarget", ["targetId": t.targetId])
        removeTab(id)
    }

    /// The tabs in order, for `browser_tabs` structured output and the app's pane.
    public func tabList() -> [(id: Int, url: String, title: String, active: Bool)] {
        tabOrder.compactMap { tabs[$0] }.map { ($0.id, $0.url, $0.title, $0.id == activeTabID) }
    }

    public func tabsText() -> String {
        if tabOrder.isEmpty { return "No tabs open. browser_open creates one." }
        return tabOrder.compactMap { tabs[$0] }.map {
            "[\($0.id)]\($0.id == activeTabID ? " *" : "") \(Self.clip($0.url, 300))" + ($0.title.isEmpty ? "" : " \"\($0.title.prefix(60))\"")
        }.joined(separator: "\n")
    }

    /// The tab to use: the given id, else the active one, else a fresh tab.
    private func tab(_ id: Int?) async throws -> Tab {
        if let id {
            guard let t = tabs[id] else { throw BrowserError("No tab \(id). Use browser_tabs to list tabs.") }
            return t
        }
        if let a = activeTabID, let t = tabs[a] { return t }
        let n = try await newTab()
        guard let t = tabs[n] else { throw BrowserError("Could not open a tab.") }
        return t
    }

    func requireTab(_ id: Int?) async throws -> Tab { try await tab(id) }

    // MARK: lifecycle

    /// Closes tabs and disposes the browser context. Persistent profiles keep their data on disk.
    public func close() async {
        pump?.cancel()
        for (_, t) in tabs { t.screencast?.finish() }
        userDrivingExpiry?.cancel()
        if let run = trace {
            // Chrome keeps recording into its buffer until told to stop.
            trace = nil
            run.autoStop?.cancel()
            if !dead {
                if !run.ended { _ = try? await conn.send("Tracing.end", sessionId: run.sessionId, timeout: .seconds(3)) }
                if let st = run.stream { conn.post("IO.close", ["handle": st], sessionId: run.sessionId) }
            }
            run.done.resumeAll(with: nil)
        }
        if let browserContextId, !dead {
            _ = try? await conn.send("Target.disposeBrowserContext", ["browserContextId": browserContextId], timeout: .seconds(5))
        } else if !dead {
            for (_, t) in tabs { _ = try? await conn.send("Target.closeTarget", ["targetId": t.targetId], timeout: .seconds(3)) }
        }
        tabs.removeAll(); tabOrder.removeAll(); sessionToTab.removeAll(); targetToTab.removeAll()
        if let subscription { conn.unsubscribe(subscription) }
        dead = true
    }

    // MARK: event handling

    private func wake(_ t: Tab) {
        t.waiters.resumeAll(with: ())
    }

    private func waitForChange(_ t: Tab) async {
        if Task.isCancelled || dead { return }
        await ContinuationBox.park(on: t.waiters, cancelled: ())
    }

    private func handle(_ e: CDPEvent) async {
        guard let sid = e.sessionId else { await handleBrowserEvent(e); return }
        guard let tid = sessionToTab[sid], let t = tabs[tid] else { return }
        let p = e.params
        switch e.method {
        case "Target.attachedToTarget":
            guard let child = p.string("sessionId") else { return }
            let type = p.object("targetInfo")?.string("type") ?? ""
            sessionToTab[child] = tid
            if let subscription { conn.route(session: child, to: subscription) }
            // Posted in order without waiting: Chrome runs one session's commands in order, so Fetch is
            // on before the paused target resumes, and the pump is free for the next event.
            conn.post("Fetch.enable", ["patterns": [["urlPattern": "*", "requestStage": "Request"]]], sessionId: child)
            if type == "iframe" || type == "page" {
                conn.post("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true], sessionId: child)
            }
            if p.bool("waitingForDebugger") == true { conn.post("Runtime.runIfWaitingForDebugger", sessionId: child) }
        case "Target.detachedFromTarget":
            if let child = p.string("sessionId"), child != t.sessionId {
                sessionToTab.removeValue(forKey: child)
                conn.unroute(session: child)
            }
        case "Fetch.requestPaused":
            handlePaused(p, tab: t, sessionId: sid)
        case "Page.frameStartedNavigating", "Page.frameRequestedNavigation":
            // A click or script started a main-frame load. Counted now, before it commits, so the
            // action that caused it waits for the new page instead of reporting the old one.
            guard let frame = p.string("frameId"), t.mainFrameId == nil || frame == t.mainFrameId else { return }
            if let kind = p.string("navigationType"), kind == "sameDocument" || kind == "historySameDocument" { return }
            if let disp = p.string("disposition"), disp != "currentTab" { return }
            t.navStarts += 1
            t.loaded = false
            wake(t)
        case "Page.frameStoppedLoading":
            // Also ends a navigation that was cancelled (a download, a 204), which never fires load.
            if let frame = p.string("frameId"), frame == t.mainFrameId, !t.loaded { t.loaded = true; wake(t) }
        case "Page.frameNavigated":
            guard let frame = p.object("frame"), frame.string("parentId") == nil else { return }
            if let fid = frame.string("id") { t.mainFrameId = fid }
            t.url = frame.string("url").map { Self.clip($0, 2000) } ?? t.url
            let loader = frame.string("loaderId")
            if loader != t.loaderId {
                t.loaderId = loader
                t.refs.invalidate()
                t.lastSnapshot = nil
                t.loaded = false
                t.navCount += 1
            }
            noteChange("tabs")
            wake(t)
        case "Page.navigatedWithinDocument":
            if let u = p.string("url") { t.url = Self.clip(u, 2000); noteChange("tabs") }
            wake(t)
        case "Page.loadEventFired":
            t.loaded = true
            wake(t)
        case "Page.javascriptDialogOpening":
            let type = p.string("type") ?? "alert"
            let msg = p.string("message") ?? ""
            conn.post("Page.handleJavaScriptDialog", ["accept": type == "beforeunload", "promptText": ""], sessionId: sid)
            t.notes.append("A \(type) dialog was dismissed automatically: \"\(msg.prefix(160))\"")
        case "Page.screencastFrame":
            guard let ackID = p.int("sessionId") else { return }
            if let m = p.object("metadata"), let w = m.double("deviceWidth"), let h = m.double("deviceHeight"), w > 0, h > 0 {
                t.viewport = (w, h)
            }
            let conn = conn
            let ack = AckOnce { conn.post("Page.screencastFrameAck", ["sessionId": ackID], sessionId: sid) }
            guard let viewer = t.screencast, let b64 = p.string("data"), let d = Data(base64Encoded: b64) else { ack.fire(); return }
            // The viewer acks once the frame is written. A frame pushed out of the buffer is acked here.
            if case .dropped(let old) = viewer.yield((d, ack.fire)) { old.ack() }
        case "Inspector.targetCrashed":
            t.notes.append("The page crashed. Reload it with browser_open.")
        case "Runtime.consoleAPICalled":
            let type = p.string("type") ?? "log"
            let level = ["error": "error", "assert": "error", "warning": "warn", "info": "info", "debug": "log"][type] ?? "log"
            let text = p.array("args").prefix(20).map { Self.describe($0) }.joined(separator: " ")
            addConsole(t, level: level, text: text, location: Self.location(p.object("stackTrace")?.array("callFrames").first))
        case "Runtime.exceptionThrown":
            let d = p.object("exceptionDetails")
            let desc = d?.object("exception")?.string("description")?.split(separator: "\n").first.map(String.init)
            let text = desc ?? d?.string("text") ?? "Uncaught exception"
            let loc = d?.string("url").map { "\(Self.clip($0, 300)):\(d?.int("lineNumber") ?? 0)" }
            addConsole(t, level: "error", text: text, location: loc)
        case "Log.entryAdded":
            let entry = p.object("entry")
            let lv = entry?.string("level") ?? "info"
            let level = lv == "warning" ? "warn" : (lv == "error" ? "error" : "info")
            addConsole(t, level: level, text: entry?.string("text") ?? "", location: entry?.string("url").map { Self.clip($0, 300) })
        case "Network.requestWillBeSent":
            guard let rid = p.string("requestId"), let req = p.object("request") else { return }
            let type = p.string("type") ?? "Other"
            var entry = t.net[rid] ?? NetworkEntry(id: rid, method: "GET", url: "", type: type, startedAt: p.double("timestamp") ?? 0)
            entry.method = req.string("method") ?? "GET"
            // Capped at capture: a page that inlines images as data: URLs would store megabytes per entry.
            entry.url = Self.clip(req.string("url") ?? "", 300)
            entry.type = type
            t.addNetwork(entry)
            noteChange("network", tab: t)
            if type != "EventSource" && type != "WebSocket" { t.inflight.insert(rid) }
            t.activity += 1
            wake(t)
        case "Network.responseReceived":
            guard let rid = p.string("requestId"), var entry = t.net[rid] else { return }
            entry.status = p.object("response")?.int("status")
            entry.mime = p.object("response")?.string("mimeType")
            if let ty = p.string("type") { entry.type = ty }
            t.net[rid] = entry
            noteChange("network", tab: t)
        case "Network.loadingFinished":
            guard let rid = p.string("requestId") else { return }
            if var entry = t.net[rid] {
                entry.durationMS = ((p.double("timestamp") ?? entry.startedAt) - entry.startedAt) * 1000
                entry.bytes = p.int("encodedDataLength")
                t.net[rid] = entry
                noteChange("network", tab: t)
            }
            t.inflight.remove(rid); t.activity += 1; wake(t)
        case "Network.loadingFailed":
            guard let rid = p.string("requestId") else { return }
            if var entry = t.net[rid] {
                entry.error = p.string("errorText") ?? "failed"
                entry.durationMS = ((p.double("timestamp") ?? entry.startedAt) - entry.startedAt) * 1000
                t.net[rid] = entry
                noteChange("network", tab: t)
            }
            t.inflight.remove(rid); t.activity += 1; wake(t)
        case "Network.webSocketCreated":
            // Fetch interception does not see WebSockets, so this one can't be stopped here. Say so.
            if let u = p.string("url"), !allowlist.allows(u) {
                let origin = Self.origin(of: u)
                if t.blockedOrigins.insert("ws:" + origin).inserted {
                    t.notes.append("The page opened a WebSocket to \(Self.clip(origin, 120)), which is not an allowed origin. The browser can't block WebSockets yet.")
                }
            }
        case "Tracing.tracingComplete":
            traceCompleted(stream: p.string("stream"))
        default: break
        }
    }

    private func handleBrowserEvent(_ e: CDPEvent) async {
        let p = e.params
        switch e.method {
        case "Target.targetCreated":
            guard let info = p.object("targetInfo"), info.string("type") == "page", let tid = info.string("targetId"),
                  let opener = info.string("openerId"), targetToTab[opener] != nil, targetToTab[tid] == nil,
                  info.string("browserContextId") == browserContextId || browserContextId == nil else { return }
            // Attached off the pump, so the next event is not held up by the attach round trips.
            Task { _ = try? await self.attach(targetId: tid) }
        case "Target.targetDestroyed":
            if let tid = p.string("targetId"), let id = targetToTab[tid] { removeTab(id) }
        case "Target.targetInfoChanged":
            guard let info = p.object("targetInfo"), let tid = info.string("targetId"), let id = targetToTab[tid], let t = tabs[id] else { return }
            if let title = info.string("title"), title != t.title { t.title = title; noteChange("tabs") }
        case "Tracing.tracingComplete":
            traceCompleted(stream: p.string("stream"))
        default: break
        }
    }

    /// Decides a paused request and posts the answer without waiting for Chrome's reply.
    private func handlePaused(_ p: JSONObject, tab t: Tab, sessionId: String) {
        guard let rid = p.string("requestId") else { return }
        let url = p.object("request")?.string("url") ?? ""
        if allowlist.allows(url) {
            conn.post("Fetch.continueRequest", ["requestId": rid], sessionId: sessionId)
        } else {
            conn.post("Fetch.failRequest", ["requestId": rid, "errorReason": "BlockedByClient"], sessionId: sessionId)
            let origin = Self.origin(of: url)
            if t.blockedOrigins.insert(origin).inserted {
                t.notes.append("Blocked a request to \(Self.clip(origin, 120)): it is not an allowed origin. Ask the user if the page needs it.")
            }
        }
    }

    private func addConsole(_ t: Tab, level: String, text: String, location: String?) {
        t.consoleSeq += 1
        t.console.append(ConsoleEntry(seq: t.consoleSeq, level: level, text: String(text.prefix(1000)), location: location))
        noteChange("console", tab: t)
    }

    // MARK: screencast change notices

    /// Shortest gap between notices to one viewer. A chatty page (console spam, polling requests) then
    /// costs the pane at most one refetch per kind a second, and a quiet page costs nothing.
    static let noticeInterval: Duration = .seconds(1)

    /// Records a change for the screencast viewers that care: `tab` for console and network, every
    /// viewer of this context for "tabs". Cheap when nobody watches.
    private func noteChange(_ kind: String, tab: Tab? = nil) {
        var any = false
        if let tab {
            if tab.screencast != nil { tab.pendingNotice.insert(kind); any = true }
        } else {
            for t in tabs.values where t.screencast != nil { t.pendingNotice.insert(kind); any = true }
        }
        guard any, noticeFlush == nil else { return }
        noticeFlush = Task { [weak self] in
            try? await Task.sleep(for: Self.noticeInterval)
            await self?.flushNotices()
        }
    }

    private func flushNotices() {
        noticeFlush = nil
        for t in tabs.values where !t.pendingNotice.isEmpty {
            let kinds = t.pendingNotice
            t.pendingNotice.removeAll()
            let data = kinds.contains("steps") ? ScreencastNotice.encode(kinds, steps: steps.items) : ScreencastNotice.encode(kinds)
            t.screencast?.yield((data, {}))
        }
    }

    // MARK: agent steps

    /// Records one agent tool call and pushes it to every viewer of this context. Free when nobody watches.
    public func recordStep(_ step: String) {
        steps.append(step)
        noteChange("steps")
    }

    public var recentSteps: [String] { steps.items }

    /// Shortens text kept from a page, so one huge value can't fill the daemon's memory.
    static func clip(_ s: String, _ n: Int) -> String {
        s.utf8.count <= n ? s : String(s.prefix(n)) + "…"
    }

    static func describe(_ obj: JSONObject) -> String {
        if let v = obj["value"] {
            if let s = v as? String { return clip(s, 1000) }
            if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : "\(n)" }
            if v is NSNull { return "null" }
        }
        return clip(obj.string("description") ?? obj.string("type") ?? "", 1000)
    }

    static func location(_ frame: JSONObject?) -> String? {
        guard let frame, let u = frame.string("url"), !u.isEmpty else { return nil }
        return "\(u):\(frame.int("lineNumber") ?? 0)"
    }

    static func origin(of url: String) -> String {
        guard let c = URLComponents(string: url), let s = c.scheme else { return url }
        if let h = c.host { return "\(s)://\(h)" + (c.port.map { ":\($0)" } ?? "") }
        return s + "://"
    }

    // MARK: waiting

    private func race(_ d: Duration, _ op: @escaping @Sendable () async -> Void) async -> Bool {
        await withTaskGroup(of: Bool.self) { g in
            g.addTask { await op(); return true }
            g.addTask { try? await Task.sleep(for: d); return false }
            let first = await g.next() ?? false
            g.cancelAll()
            return first
        }
    }

    private func loadLoop(_ tid: Int) async {
        while !Task.isCancelled {
            guard let t = tabs[tid], !t.loaded else { return }
            await waitForChange(t)
        }
    }

    private func idleLoop(_ tid: Int, quiet: Duration) async {
        while !Task.isCancelled {
            guard let t = tabs[tid] else { return }
            if t.inflight.isEmpty {
                let mark = t.activity
                try? await Task.sleep(for: quiet)
                if Task.isCancelled { return }
                if let t2 = tabs[tid], t2.inflight.isEmpty, t2.activity == mark { return }
            } else {
                await waitForChange(t)
            }
        }
    }

    private func urlLoop(_ tid: Int, contains: String) async {
        while !Task.isCancelled {
            guard let t = tabs[tid], !t.url.contains(contains) else { return }
            await waitForChange(t)
        }
    }

    @discardableResult
    func waitLoaded(_ t: Tab, timeout: Duration) async -> Bool {
        let tid = t.id
        return await race(timeout) { await self.loadLoop(tid) }
    }

    @discardableResult
    func waitIdle(_ t: Tab, quiet: Duration, timeout: Duration) async -> Bool {
        let tid = t.id
        return await race(timeout) { await self.idleLoop(tid, quiet: quiet) }
    }

    // MARK: navigation

    static func normalizeURL(_ input: String) -> String {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains("://") || t.hasPrefix("about:") || t.hasPrefix("data:") { return t }
        let host = t.split(separator: "/").first.map(String.init)?.split(separator: ":").first.map(String.init) ?? t
        let local = host == "localhost" || host.hasSuffix(".local") || host.hasPrefix("127.") || host == "[::1]"
        return (local ? "http://" : "https://") + t
    }

    @discardableResult
    func navigate(_ t: Tab, to input: String) async throws -> String {
        let url = Self.normalizeURL(input)
        guard allowlist.allows(url) else {
            throw BrowserError("\(Self.origin(of: url)) is not an allowed origin for this browser. Passing allow_origin (for example \"\(URL(string: url)?.host ?? "example.com")\") asks the user to permit it.")
        }
        t.loaded = false
        t.notes.removeAll()
        let r = try await conn.send("Page.navigate", ["url": url], sessionId: t.sessionId, timeout: .seconds(45))
        if let err = r.string("errorText") {
            throw BrowserError("Navigation to \(url) failed: \(err)")
        }
        if r.string("loaderId") == nil { t.loaded = true }   // same-document navigation
        if await !waitLoaded(t, timeout: .seconds(30)) {
            t.notes.append("The page's load event did not fire within 30 s; it may still be loading.")
        }
        await waitIdle(t, quiet: .milliseconds(500), timeout: .seconds(5))
        return url
    }

    public func open(url: String, inNewTab: Bool, tabID: Int?) async throws -> String {
        let t: Tab
        if inNewTab { t = try await tab(try await newTab()) } else { t = try await tab(tabID) }
        activeTabID = t.id
        let m = mark(t)
        try await navigate(t, to: url)
        return await finish(t, mark: m, prefix: "Opened.")
    }

    public func reload(tabID: Int?) async throws -> String {
        let t = try await tab(tabID)
        let m = mark(t)
        t.loaded = false
        _ = try await conn.send("Page.reload", sessionId: t.sessionId)
        if await !waitLoaded(t, timeout: .seconds(30)) {
            t.notes.append("The page's load event did not fire within 30 s; it may still be loading.")
        }
        await waitIdle(t, quiet: .milliseconds(500), timeout: .seconds(5))
        return await finish(t, mark: m, prefix: "Reloaded.")
    }

    // MARK: results

    func mark(_ t: Tab) -> ActionMark { ActionMark(consoleSeq: t.consoleSeq, navCount: t.navCount, navStarts: t.navStarts) }

    static func navigated(_ t: Tab, since m: ActionMark) -> Bool { t.navCount != m.navCount || t.navStarts != m.navStarts }

    func pageInfo(_ t: Tab) async -> (url: String, title: String) {
        if let r = try? await conn.send("Runtime.evaluate", ["expression": "[location.href, document.title]", "returnByValue": true],
                                        sessionId: t.sessionId, timeout: .seconds(5)),
           let arr = r.object("result")?.rawArray("value") as? [String], arr.count == 2 {
            t.url = arr[0]; t.title = arr[1]
        }
        return (t.url, t.title)
    }

    /// Settles after an action and builds the short result: url, title, new console errors, notes.
    func finish(_ t: Tab, mark m: ActionMark, prefix: String, extra: [String] = []) async -> String {
        var waitedForLoad = false
        if Self.navigated(t, since: m) {
            waitedForLoad = true
        } else {
            await waitIdle(t, quiet: .milliseconds(250), timeout: .milliseconds(1500))
            // The navigation may start only after the input settles (a script handler, a slow click).
            waitedForLoad = Self.navigated(t, since: m)
        }
        if waitedForLoad {
            if await !waitLoaded(t, timeout: .seconds(15)) {
                t.notes.append("A page load started but did not finish within 15 s.")
            }
            await waitIdle(t, quiet: .milliseconds(400), timeout: .seconds(4))
        }
        let info = await pageInfo(t)
        var lines = [prefix] + extra
        lines.append("url: \(info.url)")
        if !info.title.isEmpty { lines.append("title: \(info.title.prefix(100))") }
        let errors = t.console.items.filter { $0.seq > m.consoleSeq && $0.level == "error" }
        for n in t.notes { lines.append(n) }
        t.notes.removeAll()
        if !errors.isEmpty {
            lines.append("new console errors (\(errors.count)):")
            lines += errors.prefix(5).map { "- " + $0.line }
        }
        // The tool layer wraps the whole result as untrusted page content.
        return lines.joined(separator: "\n")
    }

    // MARK: element resolution

    func resolve(_ t: Tab, _ target: ElementTarget) async throws -> Int {
        if let ref = target.ref, !ref.isEmpty {
            guard let n = t.refs.node(forRef: ref) else {
                throw BrowserError("Ref \(ref) is not valid for the current page. Take a new snapshot with browser_snapshot and use a fresh ref.")
            }
            return n
        }
        if let sel = target.selector, !sel.isEmpty {
            let r = try await conn.send("Runtime.evaluate", ["expression": "document.querySelector(\(JS.literal(sel)))"], sessionId: t.sessionId)
            if let ex = r.object("exceptionDetails") { throw BrowserError("Invalid selector: \(String((ex.object("exception")?.string("description") ?? sel).prefix(120)))") }
            return try await backendNode(t, objectId: r.object("result")?.string("objectId"), missing: "No element matches selector \(sel).")
        }
        let isLabel = !(target.label ?? "").isEmpty
        guard let q = isLabel ? target.label : target.text, !q.isEmpty else {
            throw BrowserError("Give a ref, selector or text for the target element.")
        }
        let r = try await conn.send("Runtime.evaluate", ["expression": JS.finder(query: q, label: isLabel), "returnByValue": true], sessionId: t.sessionId)
        let v = r.object("result")?.object("value")
        let count = v?.int("count") ?? 0
        if count == 0 { throw BrowserError("No visible element with \(isLabel ? "label" : "text") \"\(q)\". Take a snapshot to see what is on the page.") }
        if count > 1 {
            let list = v?.stringArray("descs").map { "- " + $0 }.joined(separator: "\n") ?? ""
            throw BrowserError("\(count) elements match \"\(q)\". Use a ref from browser_snapshot to pick one.\n\(list)")
        }
        let first = try await conn.send("Runtime.evaluate", ["expression": "window.__jcCand[0]"], sessionId: t.sessionId)
        return try await backendNode(t, objectId: first.object("result")?.string("objectId"), missing: "The element disappeared.")
    }

    private func backendNode(_ t: Tab, objectId: String?, missing: String) async throws -> Int {
        guard let objectId else { throw BrowserError(missing) }
        defer { Task { _ = try? await self.conn.send("Runtime.releaseObject", ["objectId": objectId], sessionId: t.sessionId) } }
        let d = try await conn.send("DOM.describeNode", ["objectId": objectId], sessionId: t.sessionId)
        guard let id = d.object("node")?.int("backendNodeId") else { throw BrowserError(missing) }
        return id
    }

    func objectID(_ t: Tab, node: Int, ref: String?) async throws -> String {
        do {
            let r = try await conn.send("DOM.resolveNode", ["backendNodeId": node], sessionId: t.sessionId)
            guard let oid = r.object("object")?.string("objectId") else { throw BrowserError("Element is gone.") }
            return oid
        } catch let e as CDPError { throw translate(e, ref: ref) }
    }

    func translate(_ e: CDPError, ref: String?) -> Error {
        if case .remote(_, _, let msg) = e, msg.localizedCaseInsensitiveContains("node") || msg.localizedCaseInsensitiveContains("find") {
            return BrowserError("\(ref.map { "Ref \($0)" } ?? "The element") is stale: it is no longer in the page. Take a new snapshot with browser_snapshot.")
        }
        return e
    }

    /// Scrolls the node into view and returns its center in viewport CSS pixels plus its box.
    func center(_ t: Tab, node: Int, ref: String?) async throws -> (x: Double, y: Double, box: (x: Double, y: Double, w: Double, h: Double)) {
        do {
            _ = try? await conn.send("DOM.scrollIntoViewIfNeeded", ["backendNodeId": node], sessionId: t.sessionId)
            let q = try await conn.send("DOM.getContentQuads", ["backendNodeId": node], sessionId: t.sessionId)
            for raw in q.rawArray("quads") {
                guard let pts = (raw as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }), pts.count == 8 else { continue }
                let xs = [pts[0], pts[2], pts[4], pts[6]], ys = [pts[1], pts[3], pts[5], pts[7]]
                let w = xs.max()! - xs.min()!, h = ys.max()! - ys.min()!
                if w > 0, h > 0 {
                    return (xs.reduce(0, +) / 4, ys.reduce(0, +) / 4, (xs.min()!, ys.min()!, w, h))
                }
            }
            throw BrowserError("The element is not visible (it has no size on screen).")
        } catch let e as CDPError { throw translate(e, ref: ref) }
    }

    // MARK: actions

    public func click(tabID: Int?, target: ElementTarget, doubleClick: Bool = false) async throws -> String {
        let t = try await tab(tabID)
        let node = try await resolve(t, target)
        let c = try await center(t, node: node, ref: target.ref)
        var extra: [String] = []
        if let oid = try? await objectID(t, node: node, ref: target.ref),
           let r = try? await conn.send("Runtime.callFunctionOn", ["objectId": oid, "functionDeclaration": JS.coveredBy,
                                                                    "arguments": [["value": c.x], ["value": c.y]], "returnByValue": true], sessionId: t.sessionId),
           let by = r.object("result")?.string("value"), !by.isEmpty {
            extra.append("Note: another element (\(by)) is on top of the target at the click point.")
        }
        let m = mark(t)
        let clicks = doubleClick ? 2 : 1
        try await mouse(t, "mouseMoved", c.x, c.y)
        for n in 1...clicks {
            try await mouse(t, "mousePressed", c.x, c.y, button: "left", clickCount: n)
            try await mouse(t, "mouseReleased", c.x, c.y, button: "left", clickCount: n)
        }
        return await finish(t, mark: m, prefix: "Clicked.", extra: extra)
    }

    public func hover(tabID: Int?, target: ElementTarget) async throws -> String {
        let t = try await tab(tabID)
        let node = try await resolve(t, target)
        let c = try await center(t, node: node, ref: target.ref)
        let m = mark(t)
        try await mouse(t, "mouseMoved", c.x, c.y)
        return await finish(t, mark: m, prefix: "Hovering.")
    }

    private func mouse(_ t: Tab, _ type: String, _ x: Double, _ y: Double, button: String = "none", clickCount: Int = 0,
                       deltaX: Double = 0, deltaY: Double = 0, modifiers: Int = 0) async throws {
        var p: JSONObject = ["type": type, "x": x, "y": y, "button": button, "clickCount": clickCount, "modifiers": modifiers,
                             "buttons": Self.buttonsMask(type: type, button: button)]
        if type == "mouseWheel" { p.dict["deltaX"] = deltaX; p.dict["deltaY"] = deltaY }
        _ = try await conn.send("Input.dispatchMouseEvent", p, sessionId: t.sessionId)
    }

    public func fill(tabID: Int?, target: ElementTarget, value: String, submit: Bool) async throws -> String {
        let t = try await tab(tabID)
        let node = try await resolve(t, target)
        let oid = try await objectID(t, node: node, ref: target.ref)
        let m = mark(t)
        do {
            _ = try await conn.send("DOM.scrollIntoViewIfNeeded", ["backendNodeId": node], sessionId: t.sessionId)
            _ = try await conn.send("DOM.focus", ["backendNodeId": node], sessionId: t.sessionId)
        } catch let e as CDPError { throw translate(e, ref: target.ref) }
        let tag = try await conn.send("Runtime.callFunctionOn", ["objectId": oid, "functionDeclaration": JS.selectAllText, "returnByValue": true], sessionId: t.sessionId)
        let tagName = tag.object("result")?.string("value") ?? ""
        if tagName == "SELECT" {
            return try await selectOption(t, oid: oid, value: value, label: nil, mark: m)
        }
        if value.isEmpty {
            _ = try await conn.send("Input.dispatchKeyEvent", ["type": "rawKeyDown", "key": "Backspace", "code": "Backspace", "windowsVirtualKeyCode": 8], sessionId: t.sessionId)
            _ = try await conn.send("Input.dispatchKeyEvent", ["type": "keyUp", "key": "Backspace", "code": "Backspace", "windowsVirtualKeyCode": 8], sessionId: t.sessionId)
        } else {
            _ = try await conn.send("Input.insertText", ["text": value], sessionId: t.sessionId)
        }
        if submit { try await sendKey(t, KeyChord.parse("Enter")) }
        return await finish(t, mark: m, prefix: submit ? "Filled and submitted." : "Filled.")
    }

    public func select(tabID: Int?, target: ElementTarget, value: String?, label: String?) async throws -> String {
        let t = try await tab(tabID)
        let node = try await resolve(t, target)
        let oid = try await objectID(t, node: node, ref: target.ref)
        return try await selectOption(t, oid: oid, value: value, label: label, mark: mark(t))
    }

    private func selectOption(_ t: Tab, oid: String, value: String?, label: String?, mark m: ActionMark) async throws -> String {
        let args: [[String: Any]] = [value.map { ["value": $0] } ?? ["value": NSNull()], label.map { ["value": $0] } ?? ["value": NSNull()]]
        let r = try await conn.send("Runtime.callFunctionOn", ["objectId": oid, "functionDeclaration": JS.selectOption, "arguments": args, "returnByValue": true], sessionId: t.sessionId)
        let v = r.object("result")?.object("value")
        if let err = v?.string("error") { throw BrowserError(err) }
        return await finish(t, mark: m, prefix: "Selected \"\(v?.string("selected") ?? "")\".")
    }

    public func press(tabID: Int?, key: String, target: ElementTarget?) async throws -> String {
        let t = try await tab(tabID)
        guard let chord = KeyChord.parse(key) else { throw BrowserError("Unknown key \"\(key)\". Use names like Enter, Escape, Tab, ArrowDown or chords like Meta+a.") }
        if let target, !target.isEmpty {
            let node = try await resolve(t, target)
            do { _ = try await conn.send("DOM.focus", ["backendNodeId": node], sessionId: t.sessionId) }
            catch let e as CDPError { throw translate(e, ref: target.ref) }
        }
        let m = mark(t)
        try await sendKey(t, chord)
        return await finish(t, mark: m, prefix: "Pressed \(key).")
    }

    private func sendKey(_ t: Tab, _ chord: KeyChord?) async throws {
        guard let c = chord else { return }
        var down: JSONObject = ["type": c.text != nil ? "keyDown" : "rawKeyDown", "key": c.key, "code": c.code,
                                "windowsVirtualKeyCode": c.keyCode, "modifiers": c.modifiers]
        if let text = c.text { down.dict["text"] = text; down.dict["unmodifiedText"] = text }
        if !c.commands.isEmpty { down.dict["commands"] = c.commands }
        _ = try await conn.send("Input.dispatchKeyEvent", down, sessionId: t.sessionId)
        _ = try await conn.send("Input.dispatchKeyEvent", ["type": "keyUp", "key": c.key, "code": c.code,
                                                           "windowsVirtualKeyCode": c.keyCode, "modifiers": c.modifiers], sessionId: t.sessionId)
    }

    public func scroll(tabID: Int?, direction: String?, amount: Int?, ref: String?) async throws -> String {
        let t = try await tab(tabID)
        if let ref, !ref.isEmpty {
            let node = try await resolve(t, ElementTarget(ref: ref))
            do { _ = try await conn.send("DOM.scrollIntoViewIfNeeded", ["backendNodeId": node], sessionId: t.sessionId) }
            catch let e as CDPError { throw translate(e, ref: ref) }
        } else {
            let dir = (direction ?? "down").lowercased()
            let expr = """
            (() => { const a = \(amount.map(String.init) ?? "null"); const dy = a ?? window.innerHeight * 0.9, dx = a ?? window.innerWidth * 0.9;
              const d = \(JS.literal(dir)); window.scrollBy(d === 'left' ? -dx : d === 'right' ? dx : 0, d === 'up' ? -dy : d === 'down' ? dy : 0); })()
            """
            _ = try await conn.send("Runtime.evaluate", ["expression": expr], sessionId: t.sessionId)
        }
        let r = try await conn.send("Runtime.evaluate", ["expression": "[Math.round(scrollX), Math.round(scrollY), document.documentElement.scrollHeight, innerHeight]", "returnByValue": true], sessionId: t.sessionId)
        let a = (r.object("result")?.rawArray("value") as? [NSNumber])?.map(\.intValue) ?? []
        return a.count == 4 ? "Scrolled. Position y=\(a[1]) of \(a[2]) (viewport \(a[3]) px high), x=\(a[0])." : "Scrolled."
    }

    public func upload(tabID: Int?, target: ElementTarget, paths: [String]) async throws -> String {
        let t = try await tab(tabID)
        guard !paths.isEmpty else { throw BrowserError("Give at least one file path.") }
        for p in paths where !FileManager.default.fileExists(atPath: p) { throw BrowserError("File not found: \(p)") }
        let node = try await resolve(t, target)
        let m = mark(t)
        do { _ = try await conn.send("DOM.setFileInputFiles", ["files": paths, "backendNodeId": node], sessionId: t.sessionId) }
        catch let e as CDPError { throw translate(e, ref: target.ref) }
        return await finish(t, mark: m, prefix: "Attached \(paths.count) file\(paths.count == 1 ? "" : "s").")
    }

    public func waitFor(tabID: Int?, text: String?, textGone: String?, selector: String?, urlContains: String?,
                        networkIdle: Bool, timeoutSeconds: Int) async throws -> String {
        let t = try await tab(tabID)
        let timeout = Double(min(max(timeoutSeconds, 1), 120))
        let m = mark(t)
        var met: [String] = []
        if let text, !text.isEmpty {
            try await waitInPage(t, cond: "document.body && document.body.innerText.includes(\(JS.literal(text)))", timeout: timeout, what: "text \"\(text)\" to appear")
            met.append("text appeared")
        }
        if let textGone, !textGone.isEmpty {
            try await waitInPage(t, cond: "!(document.body && document.body.innerText.includes(\(JS.literal(textGone))))", timeout: timeout, what: "text \"\(textGone)\" to disappear")
            met.append("text gone")
        }
        if let selector, !selector.isEmpty {
            try await waitInPage(t, cond: "!!document.querySelector(\(JS.literal(selector)))", timeout: timeout, what: "selector \(selector)")
            met.append("selector found")
        }
        if let urlContains, !urlContains.isEmpty {
            let tid = t.id
            let ok = await race(.seconds(timeout)) { await self.urlLoop(tid, contains: urlContains) }
            if !ok { throw BrowserError("Timed out after \(Int(timeout)) s waiting for the URL to contain \"\(urlContains)\". Current URL: \(t.url)") }
            met.append("url matched")
        }
        if networkIdle || met.isEmpty {
            let ok = await waitIdle(t, quiet: .milliseconds(500), timeout: .seconds(timeout))
            if !ok { throw BrowserError("Timed out after \(Int(timeout)) s waiting for the network to go idle (\(t.inflight.count) requests still open).") }
            met.append("network idle")
        }
        return await finish(t, mark: m, prefix: "Condition met: " + met.joined(separator: ", ") + ".")
    }

    /// Event driven in the page: a MutationObserver resolves a promise when the condition holds.
    private func waitInPage(_ t: Tab, cond: String, timeout: Double, what: String) async throws {
        let expr = """
        new Promise(res => {
          const ok = () => { try { return !!(\(cond)); } catch (e) { return false; } };
          if (ok()) return res(true);
          const mo = new MutationObserver(() => { if (ok()) { mo.disconnect(); clearTimeout(tm); res(true); } });
          mo.observe(document, { subtree: true, childList: true, characterData: true, attributes: true });
          const tm = setTimeout(() => { mo.disconnect(); res(ok()); }, \(Int(timeout * 1000)));
        })
        """
        let r: JSONObject
        do {
            r = try await conn.send("Runtime.evaluate", ["expression": expr, "awaitPromise": true, "returnByValue": true],
                                    sessionId: t.sessionId, timeout: .seconds(timeout + 10))
        } catch CDPError.timeout {
            conn.post("Runtime.terminateExecution", sessionId: t.sessionId)
            throw BrowserError("The page did not answer within \(Int(timeout + 10)) s (its main thread may be busy), so the script was stopped.")
        }
        if r.object("result")?.bool("value") != true { throw BrowserError("Timed out after \(Int(timeout)) s waiting for \(what).") }
    }

    // MARK: reading

    public func snapshot(tabID: Int?, interactiveOnly: Bool, target: ElementTarget?, maxChars: Int, delta: Bool, full: Bool = false) async throws -> String {
        let t = try await tab(tabID)
        var scope: Int?
        if let target, !target.isEmpty { scope = try await resolve(t, target) }
        var ax = try await conn.send("Accessibility.getFullAXTree", sessionId: t.sessionId, timeout: .seconds(30))
        if ax.array("nodes").isEmpty {
            _ = try? await conn.send("Accessibility.enable", sessionId: t.sessionId)
            ax = try await conn.send("Accessibility.getFullAXTree", sessionId: t.sessionId, timeout: .seconds(30))
        }
        var hidden = HiddenNodes()
        if let snap = try? await conn.send("DOMSnapshot.captureSnapshot", ["computedStyles": ["opacity"]], sessionId: t.sessionId, timeout: .seconds(30)) {
            hidden = HiddenNodes.from(domSnapshot: snap)
        }
        let lines = SnapshotRenderer.render(axNodes: ax.array("nodes"), hidden: hidden,
                                            options: SnapshotOptions(interactiveOnly: interactiveOnly, scopeBackendNode: scope, maxChars: maxChars, full: full),
                                            refs: &t.refs, pageURL: t.url)
        let header = "page: \(Self.clip(t.url, 300))" + (t.title.isEmpty ? "" : " \"\(t.title.prefix(80))\"")
        if lines.isEmpty { return header + "\n(empty: the page has no accessible content yet; wait for it to load)" }
        // Full-detail lines differ from concise ones, so only concise snapshots feed `delta`.
        let cacheable = scope == nil && !interactiveOnly && !full
        defer { if cacheable { t.lastSnapshot = lines } }
        if delta, cacheable, let old = t.lastSnapshot {
            let d = SnapshotDiff.delta(old: old, new: lines)
            return header + "\n" + SnapshotDiff.render(added: d.added, removed: d.removed, total: lines.count, maxChars: maxChars)
        }
        return header + "\n" + SnapshotRenderer.capped(lines, maxChars: maxChars)
    }

    public func consoleText(tabID: Int?, minLevel: String?, maxLines: Int, clear: Bool) async throws -> String {
        let t = try await tab(tabID)
        let floor = ConsoleEntry.rank[minLevel ?? "log"] ?? 0
        let all = t.console.items.filter { (ConsoleEntry.rank[$0.level] ?? 0) >= floor }
        let shown = all.suffix(max(1, maxLines))
        if clear { t.console.removeAll() }
        if shown.isEmpty { return "No console messages." }
        return shown.map(\.line).joined(separator: "\n") + (all.count > shown.count ? "\n(\(all.count - shown.count) older messages omitted)" : "")
    }

    public func networkText(tabID: Int?, urlContains: String?, failedOnly: Bool, includeBodies: Bool, maxEntries: Int, clear: Bool) async throws -> String {
        let t = try await tab(tabID)
        let noisy: Set<String> = ["Image", "Font", "Media", "Ping", "Manifest", "Other"]
        var entries = t.netOrder.compactMap { t.net[$0] }.filter { $0.failed || !noisy.contains($0.type) }
        if let u = urlContains, !u.isEmpty { entries = entries.filter { $0.url.contains(u) } }
        if failedOnly { entries = entries.filter(\.failed) }
        let shown = Array(entries.suffix(max(1, maxEntries)))
        var lines: [String] = []
        // Bodies are fetched one by one from Chrome; a handful is what an agent can read anyway.
        var bodies = 0
        for e in shown {
            lines.append(e.line)
            if includeBodies, bodies < 10, e.error == nil, ["XHR", "Fetch", "Document"].contains(e.type),
               let b = try? await conn.send("Network.getResponseBody", ["requestId": e.id], sessionId: t.sessionId, timeout: .seconds(5)),
               var body = b.string("body") {
                bodies += 1
                if b.bool("base64Encoded") == true { body = "(binary, \(body.count) base64 chars)" }
                lines.append("  body: " + String(body.prefix(1500)).replacingOccurrences(of: "\n", with: " "))
            }
        }
        if clear { t.netOrder.removeAll(); t.net.removeAll() }
        if lines.isEmpty { return "No matching network requests." }
        return lines.joined(separator: "\n")
    }

    public func evaluate(tabID: Int?, expression: String) async throws -> String {
        let t = try await tab(tabID)
        func run(_ expr: String) async throws -> JSONObject {
            do {
                return try await conn.send("Runtime.evaluate", ["expression": expr, "returnByValue": true, "awaitPromise": true, "userGesture": true, "generatePreview": false],
                                           sessionId: t.sessionId, timeout: .seconds(40))
            } catch CDPError.timeout {
                // A loop like while(1){} would otherwise wedge the tab for every later call.
                conn.post("Runtime.terminateExecution", sessionId: t.sessionId)
                throw BrowserError("The script ran for more than 40 s and was stopped.")
            }
        }
        var r = try await run(expression)
        if let ex = r.object("exceptionDetails"), (ex.object("exception")?.string("className") ?? "") == "SyntaxError" {
            let retry = try await run("(async () => { \(expression) })()")
            if retry.object("exceptionDetails") == nil { r = retry }
        }
        if let ex = r.object("exceptionDetails") {
            let msg = ex.object("exception")?.string("description") ?? ex.string("text") ?? "error"
            throw BrowserError("JavaScript error: " + String(msg.prefix(600)))
        }
        let res = r.object("result")
        var text: String
        if let v = res?["value"] {
            if let s = v as? String { text = s }
            else if let d = try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes]), let s = String(data: d, encoding: .utf8) { text = s }
            else { text = "\(v)" }
        } else { text = res?.string("description") ?? res?.string("type") ?? "undefined" }
        if text.count > 8000 { text = String(text.prefix(8000)) + "\n… truncated" }
        return text
    }

    // MARK: screenshots

    /// Longest side of a returned screenshot in pixels. Model image inputs over about 8000 px are
    /// rejected and anything over about 2000 px is scaled down by the API anyway, so larger costs
    /// tokens for nothing.
    static let maxImageEdge = 2000.0

    /// Scale and CSS height for a capture of `width` x `height` CSS px: the width fits `maxWidth`, and
    /// both sides fit `maxEdge` after scaling. With `cut` a tall capture keeps its scale and loses its
    /// bottom instead (a 1280 px wide page stays readable); `cut` in the result says it did.
    static func screenshotPlan(width w: Double, height h: Double, dpr: Double, maxWidth: Int,
                               maxEdge: Double = maxImageEdge, cutTall: Bool) -> (scale: Double, height: Double, cut: Bool) {
        let pw = max(1, w * dpr), ph = max(1, h * dpr)
        var scale = min(1, Double(maxWidth) / pw, maxEdge / pw)
        if ph * scale <= maxEdge { return (scale, h, false) }
        if cutTall { return (scale, max(1, (maxEdge / (dpr * scale)).rounded(.down)), true) }
        scale = min(scale, maxEdge / ph)
        return (scale, h, false)
    }

    public func screenshot(tabID: Int?, fullPage: Bool, target: ElementTarget?, maxWidth: Int, ifChanged: Bool) async throws -> [BrowserBlock] {
        let t = try await tab(tabID)
        var clip: [String: Any]?
        var outW = 0
        var cutNote: String?
        let dpr = emulation.scale
        if let target, !target.isEmpty {
            let node = try await resolve(t, target)
            let c = try await center(t, node: node, ref: target.ref)
            let m = try await conn.send("Page.getLayoutMetrics", sessionId: t.sessionId)
            let vp = m.object("cssVisualViewport")
            let px = vp?.double("pageX") ?? 0, py = vp?.double("pageY") ?? 0
            let plan = Self.screenshotPlan(width: c.box.w, height: c.box.h, dpr: dpr, maxWidth: maxWidth, cutTall: false)
            clip = ["x": c.box.x + px, "y": c.box.y + py, "width": c.box.w, "height": plan.height, "scale": plan.scale]
            outW = Int(c.box.w * dpr * plan.scale)
        } else {
            let m = try await conn.send("Page.getLayoutMetrics", sessionId: t.sessionId)
            if fullPage, let cs = m.object("cssContentSize") {
                let w = cs.double("width") ?? 1280, h = cs.double("height") ?? 800
                let plan = Self.screenshotPlan(width: w, height: h, dpr: dpr, maxWidth: maxWidth, cutTall: true)
                clip = ["x": 0, "y": 0, "width": w, "height": plan.height, "scale": plan.scale]
                outW = Int(w * dpr * plan.scale)
                if plan.cut {
                    cutNote = "The page is \(Int(h)) px tall; this shows the top \(Int(plan.height)) px. Scroll and take another screenshot for the rest."
                }
            } else if let vp = m.object("cssVisualViewport") {
                let w = vp.double("clientWidth") ?? 1280, h = vp.double("clientHeight") ?? 800
                let plan = Self.screenshotPlan(width: w, height: h, dpr: dpr, maxWidth: maxWidth, cutTall: false)
                clip = ["x": vp.double("pageX") ?? 0, "y": vp.double("pageY") ?? 0, "width": w, "height": h, "scale": plan.scale]
                outW = Int(w * dpr * plan.scale)
            }
        }
        var params: JSONObject = ["format": "jpeg", "quality": 70, "optimizeForSpeed": true, "fromSurface": true]
        if let clip { params.dict["clip"] = clip }
        if fullPage { params.dict["captureBeyondViewport"] = true }
        let r = try await conn.send("Page.captureScreenshot", params, sessionId: t.sessionId, timeout: .seconds(30))
        guard let b64 = r.string("data"), let data = Data(base64Encoded: b64) else { throw BrowserError("The browser returned no image.") }
        let h = FNV.hash(data)
        if ifChanged, t.lastShotHash == h { return [.text("unchanged")] }
        t.lastShotHash = h
        let caption = "Screenshot \(outW > 0 ? "\(outW) px wide, " : "")\(data.count / 1024) KB jpeg." + (cutNote.map { " " + $0 } ?? "")
        return [.image(data, mimeType: "image/jpeg"), .text(caption)]
    }

    public func pdf(tabID: Int?, path: String) async throws -> String {
        let t = try await tab(tabID)
        let r = try await conn.send("Page.printToPDF", ["printBackground": true, "preferCSSPageSize": true], sessionId: t.sessionId, timeout: .seconds(60))
        guard let b64 = r.string("data"), let data = Data(base64Encoded: b64) else { throw BrowserError("The browser returned no PDF.") }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path))
        return "Saved PDF (\(data.count / 1024) KB) to \(path)."
    }

    // MARK: emulation

    private func applyEmulation(_ t: Tab) async throws {
        let sid = t.sessionId
        let e = emulation
        if let w = e.width, let h = e.height {
            _ = try await conn.send("Emulation.setDeviceMetricsOverride", ["width": w, "height": h, "deviceScaleFactor": e.scale, "mobile": e.mobile], sessionId: sid)
            _ = try await conn.send("Emulation.setTouchEmulationEnabled", ["enabled": e.mobile], sessionId: sid)
        }
        if let ua = e.userAgent { _ = try await conn.send("Emulation.setUserAgentOverride", ["userAgent": ua], sessionId: sid) }
        if let cs = e.colorScheme {
            _ = try await conn.send("Emulation.setEmulatedMedia", ["features": [["name": "prefers-color-scheme", "value": cs]]], sessionId: sid)
        }
        if let n = e.network {
            _ = try await conn.send("Network.emulateNetworkConditions", ["offline": n.offline, "latency": n.latency, "downloadThroughput": n.down, "uploadThroughput": n.up], sessionId: sid)
        }
    }

    private func clearEmulation(_ t: Tab) async {
        let sid = t.sessionId
        _ = try? await conn.send("Emulation.clearDeviceMetricsOverride", sessionId: sid)
        _ = try? await conn.send("Emulation.setTouchEmulationEnabled", ["enabled": false], sessionId: sid)
        _ = try? await conn.send("Emulation.setUserAgentOverride", ["userAgent": ""], sessionId: sid)
        _ = try? await conn.send("Emulation.setEmulatedMedia", ["features": []], sessionId: sid)
        _ = try? await conn.send("Network.emulateNetworkConditions", ["offline": false, "latency": 0, "downloadThroughput": -1, "uploadThroughput": -1], sessionId: sid)
    }

    public func emulate(device: String?, width: Int?, height: Int?, colorScheme: String?, network: String?, reset: Bool) async throws -> String {
        // The viewport may change size: frame metadata from before no longer maps clicks.
        emulationRevision += 1
        for t in tabs.values { t.viewport = nil }
        if reset {
            emulation = EmulationState()
            for t in tabs.values { await clearEmulation(t) }
            return "Emulation reset."
        }
        var notes: [String] = []
        if let device, !device.isEmpty {
            guard let p = DevicePreset.named(device) else { throw BrowserError("Unknown device \"\(device)\". Use iPhone 17, Pixel 9, iPad or Desktop 1440.") }
            emulation.width = p.width; emulation.height = p.height; emulation.scale = p.scale
            emulation.mobile = p.mobile; emulation.userAgent = p.userAgent; emulation.label = p.name
            notes.append("\(p.name) (\(p.width)x\(p.height) @\(p.scale)x)")
        }
        if let width, let height {
            emulation.width = width; emulation.height = height
            if device == nil { emulation.scale = 1; emulation.mobile = false; emulation.userAgent = nil }
            notes.append("viewport \(width)x\(height)")
        }
        if let colorScheme, !colorScheme.isEmpty {
            guard ["light", "dark", "no-preference"].contains(colorScheme) else { throw BrowserError("colorScheme must be light, dark or no-preference.") }
            emulation.colorScheme = colorScheme
            notes.append("\(colorScheme) color scheme")
        }
        if let network, !network.isEmpty {
            guard let n = NetworkProfile.named(network) else { throw BrowserError("network must be offline, slow3g, fast3g, 4g or none.") }
            emulation.network = n
            notes.append("network \(network)")
        }
        if notes.isEmpty { throw BrowserError("Nothing to emulate. Pass device, width and height, colorScheme or network.") }
        for t in tabs.values { try await applyEmulation(t) }
        return "Emulating " + notes.joined(separator: ", ") + " on \(tabs.count) tab\(tabs.count == 1 ? "" : "s") and new tabs."
    }

    // MARK: cookies and traces

    public func cookies(clear: Bool, includeValues: Bool) async throws -> String {
        var p: JSONObject = [:]
        if let browserContextId { p.dict["browserContextId"] = browserContextId }
        if clear {
            _ = try await conn.send("Storage.clearCookies", p)
            return "Cleared all cookies in this browser context."
        }
        let r = try await conn.send("Storage.getCookies", p)
        let list = r.array("cookies")
        if list.isEmpty { return "No cookies." }
        let lines = list.prefix(100).map { c -> String in
            var s = "\(c.string("name") ?? "?") @ \(c.string("domain") ?? "")\(c.string("path") ?? "/")"
            if c.bool("httpOnly") == true { s += " httpOnly" }
            if c.bool("secure") == true { s += " secure" }
            if includeValues, let v = c.string("value") { s += " value=\(v.prefix(60))" }
            return s
        }
        return "\(list.count) cookies" + (includeValues ? "" : " (values hidden; pass includeValues to show)") + ":\n" + lines.joined(separator: "\n")
    }

    /// Longest a trace records before it stops by itself.
    static let traceMaxDuration: Duration = .seconds(60)
    /// Trace bytes read back from Chrome at most. The summary needs a few event kinds, not the whole trace.
    static let traceMaxBytes = 20_000_000

    /// Records the active tab only (its session), with a bounded buffer that stops when full and a
    /// timer that ends the trace after `traceMaxDuration`.
    public func traceStart() async throws -> String {
        guard trace == nil else { throw BrowserError("A trace is already running. Call browser_trace with action stop.") }
        let t = try await tab(nil)
        _ = try await conn.send("Tracing.start", [
            "traceConfig": ["recordMode": "recordUntilFull", "traceBufferSizeInKb": 20_000,
                            "includedCategories": ["devtools.timeline", "disabled-by-default-devtools.timeline", "loading", "rail", "blink.user_timing"]],
            "transferMode": "ReturnAsStream",
        ], sessionId: t.sessionId)
        let run = TraceRun(sessionId: t.sessionId)
        trace = run
        run.autoStop = Task { [weak self] in
            try? await Task.sleep(for: Self.traceMaxDuration)
            if Task.isCancelled { return }
            await self?.endTrace(run)
        }
        return "Tracing started (stops by itself after \(Int(Self.traceMaxDuration.components.seconds)) s). Interact with the page, then call browser_trace with action stop for a summary."
    }

    private func endTrace(_ run: TraceRun) async {
        guard !run.ended else { return }
        run.ended = true
        do {
            _ = try await conn.send("Tracing.end", sessionId: run.sessionId, timeout: .seconds(10))
        } catch {
            run.done.resumeAll(with: nil)
        }
    }

    private func traceCompleted(stream: String?) {
        guard let run = trace else { return }
        run.stream = stream
        run.done.resumeAll(with: stream)
    }

    public func traceStop() async throws -> String {
        guard let run = trace else { throw BrowserError("No trace is running.") }
        run.autoStop?.cancel()
        await endTrace(run)
        let stream = await Self.waitTrace(run.done, timeout: .seconds(60))
        if trace === run { trace = nil }
        guard let stream else { throw BrowserError("The trace did not finish.") }
        defer { conn.post("IO.close", ["handle": stream], sessionId: run.sessionId) }
        var scanner = TraceScanner()
        var bytes = 0
        while true {
            let r = try await conn.send("IO.read", ["handle": stream, "size": 1_048_576], sessionId: run.sessionId, timeout: .seconds(30))
            var chunk = r.string("data") ?? ""
            if r.bool("base64Encoded") == true, let d = Data(base64Encoded: chunk) { chunk = String(decoding: d, as: UTF8.self) }
            bytes += chunk.utf8.count
            scanner.feed(chunk.utf8)
            if r.bool("eof") == true { break }
            if bytes > Self.traceMaxBytes { scanner.truncated = true; break }
        }
        return scanner.summary.text + (scanner.truncated ? "\n(Trace cut at \(Self.traceMaxBytes / 1_000_000) MB; the summary covers the start.)" : "")
    }

    /// The stream handle, or nil when the trace did not complete within `timeout`.
    private static func waitTrace(_ box: ContinuationBox<String?>, timeout: Duration) async -> String? {
        await withTaskGroup(of: String??.self) { g in
            g.addTask { .some(await ContinuationBox.park(on: box, cancelled: nil)) }
            g.addTask { try? await Task.sleep(for: timeout); return .none }
            let first = await g.next() ?? .none
            g.cancelAll()
            return first ?? nil
        }
    }

    // MARK: screencast and input forwarding (for the app's browser pane)

    /// JPEG frames of a tab, plus change notices (see `ScreencastItem`). Frames stop and the screencast
    /// ends when the stream is cancelled.
    public func screencast(tabID: Int?, maxWidth: Int, onEnd: @escaping @Sendable () -> Void = {}) async throws -> AsyncStream<ScreencastItem> {
        let t = try await tab(tabID)
        t.screencastGen += 1
        let gen = t.screencastGen
        t.screencast?.finish()
        let (stream, cont) = AsyncStream<ScreencastItem>.makeStream(bufferingPolicy: .bufferingNewest(2))
        t.screencast = cont
        t.pendingNotice.removeAll()
        // An empty notice first: tells the viewer this stream pushes changes, so it can stop polling.
        // It carries the steps so far, so the pane's "Agent steps" fills at once.
        cont.yield((steps.items.isEmpty ? ScreencastNotice.encode([]) : ScreencastNotice.encode([], steps: steps.items), {}))
        _ = try await conn.send("Page.startScreencast", ["format": "jpeg", "quality": 60, "maxWidth": maxWidth, "everyNthFrame": 2], sessionId: t.sessionId)
        let tid = t.id
        cont.onTermination = { _ in
            onEnd()
            Task { await self.stopScreencast(tabID: tid, generation: gen) }
        }
        return stream
    }

    /// Stops the screencast `generation` started. An older viewer's teardown, arriving after a new
    /// viewer took over the tab, finds a newer generation and leaves it running.
    func stopScreencast(tabID: Int, generation: Int) async {
        guard let t = tabs[tabID], t.screencastGen == generation else { return }
        t.screencast = nil
        t.pendingNotice.removeAll()
        if !dead { _ = try? await conn.send("Page.stopScreencast", sessionId: t.sessionId, timeout: .seconds(3)) }
    }

    /// type: mousePressed, mouseReleased, mouseMoved or mouseWheel. Coordinates are CSS pixels in the viewport.
    /// A move with button "none" is a hover; a move with a button is a drag (the button is held down).
    public func forwardMouse(tabID: Int?, type: String, x: Double, y: Double, button: String = "left", clickCount: Int = 1,
                             deltaX: Double = 0, deltaY: Double = 0, modifiers: Int = 0) async throws {
        let t = try await tab(tabID)
        let n = Self.normalizedMouse(type: type, button: button, clickCount: clickCount)
        try await mouse(t, type, x, y, button: n.button, clickCount: n.clickCount, deltaX: deltaX, deltaY: deltaY, modifiers: modifiers)
    }

    /// CDP `buttons` bitmask (left 1, right 2, middle 4) of the buttons held during the event. Chrome
    /// needs it on moves to treat them as a drag; a release leaves nothing held.
    static func buttonsMask(type: String, button: String) -> Int {
        guard type == "mousePressed" || type == "mouseMoved" else { return 0 }
        switch button {
        case "left": return 1
        case "right": return 2
        case "middle": return 4
        default: return 0
        }
    }

    /// Moves and wheel events carry no click count, and only known buttons pass.
    static func normalizedMouse(type: String, button: String, clickCount: Int) -> (button: String, clickCount: Int) {
        let b = ["left", "right", "middle", "none"].contains(button) ? button : "left"
        if type == "mouseMoved" || type == "mouseWheel" { return (type == "mouseWheel" ? "none" : b, 0) }
        return (b == "none" ? "left" : b, max(1, clickCount))
    }

    /// type: keyDown, keyUp, rawKeyDown or char.
    public func forwardKey(tabID: Int?, type: String, key: String, code: String, text: String?, keyCode: Int, modifiers: Int = 0) async throws {
        let t = try await tab(tabID)
        var p: JSONObject = ["type": type, "key": key, "code": code, "windowsVirtualKeyCode": keyCode, "modifiers": modifiers]
        if let text { p.dict["text"] = text }
        _ = try await conn.send("Input.dispatchKeyEvent", p, sessionId: t.sessionId)
    }

    public func forwardText(tabID: Int?, text: String) async throws {
        let t = try await tab(tabID)
        _ = try await conn.send("Input.insertText", ["text": text], sessionId: t.sessionId)
    }

    /// The viewport in CSS px from the last screencast frame, nil before one or after an emulation change.
    public func viewportSize(tabID: Int?) -> (w: Double, h: Double)? {
        guard let id = tabID ?? activeTabID, let t = tabs[id] else { return nil }
        return t.viewport
    }

    /// Current url and title of a tab, for the pane's address bar.
    public func tabInfo(tabID: Int?) async throws -> (id: Int, url: String, title: String) {
        let t = try await tab(tabID)
        return (t.id, t.url, t.title)
    }
}

/// Continuations waiting for something, behind a lock so any executor may add, resume or drop one.
/// The actor used to store them from inside `withCheckedContinuation`'s body; under Swift 6.2 that
/// body can run off the actor's executor, and the runtime's isolation check aborted the daemon.
final class ContinuationBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [UUID: CheckedContinuation<Value, Never>] = [:]
    /// Set by `resumeAll`; a waiter that arrives after it gets the value at once.
    private var result: Value?
    private let oneShot: Bool

    /// `oneShot`: keep the first value for late waiters (a trace's result). Otherwise each
    /// `resumeAll` wakes only who is waiting now (a page change).
    init(oneShot: Bool = false) { self.oneShot = oneShot }

    func resumeAll(with value: Value) {
        lock.lock()
        let all = waiting
        waiting.removeAll()
        if oneShot { result = value }
        lock.unlock()
        for (_, c) in all { c.resume(returning: value) }
    }

    /// `cancelled` is returned at once when the task was cancelled before this ran: its `drop` then
    /// found nothing to wake, and parking would hang. The check is under the lock `drop` takes, and
    /// Swift sets the cancelled flag before it calls the handler, so one of the two always wins.
    private func add(_ id: UUID, _ c: CheckedContinuation<Value, Never>, cancelled: Value) {
        lock.lock()
        if let result { lock.unlock(); c.resume(returning: result); return }
        if Task.isCancelled { lock.unlock(); c.resume(returning: cancelled); return }
        waiting[id] = c
        lock.unlock()
    }

    private func drop(_ id: UUID, with value: Value) {
        lock.lock()
        let c = waiting.removeValue(forKey: id)
        lock.unlock()
        c?.resume(returning: value)
    }

    /// Waits for the next `resumeAll`; cancellation returns `cancelled`. Nonisolated, so nothing
    /// actor-bound runs inside the continuation.
    nonisolated static func park(on box: ContinuationBox<Value>, cancelled: Value) async -> Value {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Value, Never>) in box.add(id, c, cancelled: cancelled) }
        } onCancel: {
            box.drop(id, with: cancelled)
        }
    }
}
