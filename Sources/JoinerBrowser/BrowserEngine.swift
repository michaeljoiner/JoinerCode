import Foundation

/// The daemon's browser: one shared headless Chrome, one isolated context per agent session,
/// and at most one extra Chrome for a named persistent profile.
public actor BrowserEngine {
    public static let shared = BrowserEngine()

    /// True when a Chrome-family browser is installed and the engine is not switched off
    /// (`JOINER_BROWSER_ENGINE=off`). Computed once per process.
    public static let isAvailable: Bool = {
        if ProcessInfo.processInfo.environment["JOINER_BROWSER_ENGINE"]?.lowercased() == "off" { return false }
        return ChromeHost.discover() != nil
    }()

    /// Asked before an agent's `allow_origin` widens its browser: the session and the new origins.
    /// True allows them. The daemon wires it to the ask-the-user attention; while it is unset, new
    /// origins are refused.
    public typealias OriginApprover = @Sendable (_ session: String?, _ origins: [String]) async -> Bool

    private let baseDir: URL
    private let idleLimit: Duration
    private let executableOverride: URL?
    private var host: ChromeHost?
    private var profileHost: (name: String, host: ChromeHost)?
    /// A persistent profile's Chrome being closed; the next profile launch waits for it.
    private var profileStopping: Task<Void, Never>?
    private var contexts: [String: BrowserContext] = [:]
    /// Context creations in flight, so parallel first calls from one session share one context.
    private var creating: [String: Task<BrowserContext, Error>] = [:]
    private var lastUsed: [String: ContinuousClock.Instant] = [:]
    private var sessionProfile: [String: String] = [:]
    private var globalOrigins: Set<String> = []
    /// Origins granted to one session's browser before or after it exists (preview URLs).
    private var sessionOrigins: [String: Set<String>] = [:]
    private var idleTask: Task<Void, Never>?
    /// Screencasts running per context (the app's browser pane is showing it).
    private var watchers: [String: Int] = [:]
    private var originApprover: OriginApprover?

    /// - Parameter idleLimit: a context unused this long is closed, and Chrome quits with the last one.
    ///   Five minutes: agents that stop using the browser rarely come back to the same page, and the
    ///   context is recreated on the next tool call (with a note that earlier tabs are gone).
    public init(baseDir: URL? = nil, idleLimit: Duration = .seconds(300), executable: URL? = nil) {
        self.baseDir = baseDir ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/JoinerCode/browser", isDirectory: true)
        self.idleLimit = idleLimit
        self.executableOverride = executable
    }

    public func setOriginApprover(_ approver: OriginApprover?) { originApprover = approver }
    var hasOriginApprover: Bool { originApprover != nil }
    func approveOrigins(session: String?, _ origins: [String]) async -> Bool {
        guard let originApprover else { return false }
        return await originApprover(session, origins)
    }

    // MARK: contexts

    static func sanitizeProfile(_ s: String) -> String {
        let ok = s.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "-" }
        let t = String(ok).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(t.prefix(40))
    }

    private func chrome() throws -> ChromeHost {
        if let host { return host }
        guard let exe = executableOverride ?? ChromeHost.discover() else { throw ChromeError.notInstalled }
        // A fresh temporary profile per launch: nothing an isolated context stores needs to outlive Chrome.
        let h = ChromeHost(executable: exe, userDataDir: baseDir.appendingPathComponent("runs", isDirectory: true), ephemeral: true)
        host = h
        return h
    }

    private func profileChrome(_ name: String) throws -> ChromeHost {
        if let p = profileHost {
            guard p.name == name else {
                throw BrowserError("Only one persistent profile can run at a time, and \"\(p.name)\" is open. Close it with browser_tabs action close_profile first.")
            }
            return p.host
        }
        guard let exe = executableOverride ?? ChromeHost.discover() else { throw ChromeError.notInstalled }
        let h = ChromeHost(executable: exe, userDataDir: baseDir.appendingPathComponent("profile-" + name, isDirectory: true))
        profileHost = (name, h)
        return h
    }

    /// The context for a session, created (and Chrome launched) on first use. Concurrent first calls
    /// share one creation.
    public func context(session: String?, profile: String? = nil) async throws -> BrowserContext {
        let skey = session ?? "default"
        var prof = profile.map(Self.sanitizeProfile)
        if prof?.isEmpty == true { prof = nil }
        if prof == nil { prof = sessionProfile[skey] }
        let key = prof.map { "profile:" + $0 } ?? skey
        var restarted = false
        if let ctx = contexts[key] {
            if await !ctx.isDead { touch(key); assignProfile(prof, to: skey); return ctx }
            if contexts[key] === ctx { contexts.removeValue(forKey: key) }
            restarted = true
        }
        if let pending = creating[key] {
            let ctx = try await pending.value
            assignProfile(prof, to: skey)
            return ctx
        }
        if prof != nil, let stopping = profileStopping { await stopping.value }
        let chromeHost: ChromeHost
        if let prof { chromeHost = try profileChrome(prof) } else { chromeHost = try chrome() }
        let origins = globalOrigins.union(sessionOrigins[skey] ?? [])
        let task = Task { try await self.makeContext(key: key, host: chromeHost, persistent: prof != nil, origins: origins, restarted: restarted) }
        creating[key] = task
        do {
            let ctx = try await task.value
            if creating[key] == task { creating.removeValue(forKey: key) }
            // Only now: a profile that failed to open must not stick to the session.
            assignProfile(prof, to: skey)
            return ctx
        } catch {
            if creating[key] == task { creating.removeValue(forKey: key) }
            if let prof, !contexts.keys.contains("profile:" + prof), let p = profileHost, p.name == prof {
                profileHost = nil
                await p.host.shutdown()
            }
            throw error
        }
    }

    private func assignProfile(_ prof: String?, to skey: String) {
        if let prof { sessionProfile[skey] = prof }
    }

    private func makeContext(key: String, host chromeHost: ChromeHost, persistent: Bool, origins: Set<String>,
                             restarted: Bool) async throws -> BrowserContext {
        let conn = try await chromeHost.connect()
        let ctx = try await BrowserContext.create(id: key, connection: conn, persistent: persistent,
                                                  allowlist: OriginAllowlist(extra: origins.sorted()))
        if restarted { await ctx.setNote("The browser was restarted, so earlier tabs and refs are gone.") }
        contexts[key] = ctx
        touch(key)
        return ctx
    }

    public func contextIDs() -> [String] { Array(contexts.keys).sorted() }

    /// The context a session already has, without launching Chrome. Used to record agent steps.
    func existingContext(session: String?) -> BrowserContext? {
        let skey = session ?? "default"
        if let prof = sessionProfile[skey] { return contexts["profile:" + prof] }
        return contexts[skey]
    }

    /// Allows an origin in every current and future context.
    public func allowOriginEverywhere(_ origin: String) async {
        guard globalOrigins.insert(OriginAllowlist.normalize(origin)).inserted else { return }
        for c in contexts.values { await c.addDefaultOrigin(origin) }
    }

    /// Allows an origin in one session's browser, now and when it is next created (a preview URL).
    public func allowOrigin(_ origin: String, session: String?) async {
        let skey = session ?? "default"
        sessionOrigins[skey, default: []].insert(OriginAllowlist.normalize(origin))
        if let c = existingContext(session: session) { await c.addDefaultOrigin(origin) }
    }

    /// The session ended: closes its context, detaches it from a shared persistent profile (closing
    /// that when no other session uses it), and stops dev servers only it owned.
    public func endSession(_ session: String) async {
        sessionOrigins.removeValue(forKey: session)
        if let prof = sessionProfile.removeValue(forKey: session), !sessionProfile.values.contains(prof) {
            await closeContext("profile:" + prof)
        }
        await closeContext(session)
        await DevServerManager.shared.sessionEnded(session)
    }

    public func closeContext(_ key: String) async {
        guard let ctx = contexts.removeValue(forKey: key) else { return }
        lastUsed.removeValue(forKey: key)
        await ctx.close()
        await stopHostsIfUnused()
    }

    public func closeProfile() async {
        for key in contexts.keys where key.hasPrefix("profile:") { await closeContext(key) }
        sessionProfile.removeAll()
        await stopProfileHost()
    }

    /// Stops the persistent profile's Chrome. A new profile launch waits for it: two Chromes on one
    /// profile directory would fight over its lock.
    private func stopProfileHost() async {
        guard let p = profileHost else { return }
        profileHost = nil
        let t = Task { await p.host.shutdown() }
        profileStopping = t
        await t.value
        if profileStopping == t { profileStopping = nil }
    }

    public func shutdown() async {
        idleTask?.cancel(); idleTask = nil
        for c in contexts.values { await c.close() }
        contexts.removeAll(); lastUsed.removeAll()
        await host?.shutdown()
        await stopProfileHost()
    }

    private func stopHostsIfUnused() async {
        if !contexts.keys.contains(where: { !$0.hasPrefix("profile:") }), !creating.keys.contains(where: { !$0.hasPrefix("profile:") }) {
            await host?.shutdown()
        }
        if !contexts.keys.contains(where: { $0.hasPrefix("profile:") }), !creating.keys.contains(where: { $0.hasPrefix("profile:") }) {
            await stopProfileHost()
        }
        if contexts.isEmpty { idleTask?.cancel(); idleTask = nil }
    }

    public func memoryReport() async -> String {
        var parts: [String] = []
        if let r = await host?.memoryReport() { parts.append("default: " + r.summary) }
        if let p = profileHost, let r = await p.host.memoryReport() { parts.append("profile \(p.name): " + r.summary) }
        return parts.isEmpty ? "Chrome is not running." : parts.joined(separator: "\n")
    }

    // MARK: idle shutdown

    private func touch(_ key: String) {
        lastUsed[key] = .now
        armIdle()
    }

    /// One timer, armed only while contexts exist: it fires when the least recently used one expires.
    private func armIdle() {
        idleTask?.cancel()
        guard let oldest = lastUsed.values.min() else { idleTask = nil; return }
        let fire = oldest.advanced(by: idleLimit)
        idleTask = Task { [weak self] in
            try? await Task.sleep(until: fire, clock: .continuous)
            if Task.isCancelled { return }
            await self?.sweep()
        }
    }

    private func sweep() async {
        let limit = idleLimit
        let expired = lastUsed.filter { $0.value.advanced(by: limit) <= .now && watchers[$0.key] == nil }.map(\.key)
        for k in lastUsed.keys where watchers[k] != nil { lastUsed[k] = .now }
        for k in expired { await closeContext(k) }
        if !contexts.isEmpty { armIdle() }
    }

    // MARK: app pane API (screencast and input forwarding)

    /// JPEG frames for the Mac app's browser pane. Cancel the stream's consumer to stop the screencast.
    /// A context with a screencast running is in use (someone is watching it) and is not closed as idle.
    public func screencast(contextID: String, tabID: Int?, maxWidth: Int = 960) async throws -> AsyncStream<ScreencastItem> {
        guard let ctx = contexts[contextID] else { throw BrowserError("No browser context \(contextID).") }
        touch(contextID)
        watchers[contextID, default: 0] += 1
        do {
            return try await ctx.screencast(tabID: tabID, maxWidth: maxWidth) { [weak self] in
                Task { await self?.unwatch(contextID) }
            }
        } catch {
            unwatch(contextID)
            throw error
        }
    }

    private func unwatch(_ key: String) {
        guard let n = watchers[key] else { return }
        watchers[key] = n > 1 ? n - 1 : nil
        // Idle time counts from when the viewer left.
        if let ctx = contexts[key] {
            touch(key)
            // Nobody is watching, so nobody can be driving.
            if watchers[key] == nil { Task { await ctx.setUserDriving(false) } }
        }
    }

    public func forwardMouse(contextID: String, tabID: Int?, type: String, x: Double, y: Double, button: String = "left",
                             clickCount: Int = 1, deltaX: Double = 0, deltaY: Double = 0, modifiers: Int = 0) async throws {
        guard let ctx = contexts[contextID] else { throw BrowserError("No browser context \(contextID).") }
        try await ctx.forwardMouse(tabID: tabID, type: type, x: x, y: y, button: button, clickCount: clickCount,
                                   deltaX: deltaX, deltaY: deltaY, modifiers: modifiers)
    }

    public func forwardKey(contextID: String, tabID: Int?, type: String, key: String, code: String, text: String?,
                           keyCode: Int, modifiers: Int = 0) async throws {
        guard let ctx = contexts[contextID] else { throw BrowserError("No browser context \(contextID).") }
        try await ctx.forwardKey(tabID: tabID, type: type, key: key, code: code, text: text, keyCode: keyCode, modifiers: modifiers)
    }

    public func forwardText(contextID: String, tabID: Int?, text: String) async throws {
        guard let ctx = contexts[contextID] else { throw BrowserError("No browser context \(contextID).") }
        try await ctx.forwardText(tabID: tabID, text: text)
    }

    /// The tab's viewport in CSS pixels as the last screencast frame reported it, nil before a frame
    /// or after an emulation change. The pane maps clicks with it instead of evaluating page script.
    public func viewportSize(contextID: String, tabID: Int?) async -> (w: Double, h: Double)? {
        guard let ctx = contexts[contextID] else { return nil }
        return await ctx.viewportSize(tabID: tabID)
    }

    /// Bumped by every emulation change in the context, so a cached viewport size can be dropped.
    public func emulationRevision(contextID: String) async -> Int {
        await contexts[contextID]?.emulationRevision ?? 0
    }

    /// The user took over (or gave back) the browser in the app's pane. While set, agent tool calls
    /// on this context fail fast. It clears by itself after `limit` and when the last viewer leaves.
    public func setUserDriving(contextID: String, _ on: Bool, limit: Duration = .seconds(600)) async throws {
        guard let ctx = contexts[contextID] else { throw BrowserError("No browser context \(contextID).") }
        await ctx.setUserDriving(on, limit: limit)
    }

    public func tabInfo(contextID: String, tabID: Int?) async throws -> (id: Int, url: String, title: String) {
        guard let ctx = contexts[contextID] else { throw BrowserError("No browser context \(contextID).") }
        return try await ctx.tabInfo(tabID: tabID)
    }
}
