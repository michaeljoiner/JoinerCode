import JoinerProtocol
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// What the daemon provides: the owner's cards, agent names, the fallback setting and the action log.
public struct CUHost: Sendable {
    /// Asks the owner whether `session` may control the app; true only for an explicit Allow.
    public var approve: @Sendable (_ session: String, _ appName: String, _ warning: String?) async -> Bool
    /// Shows the "in control" card with Stop. `onStop` gets the card's id when the card goes for any reason
    /// (Stop, dismissal, `endCard`); the engine ignores cards it ended itself. Returns the card id, or nil.
    public var showControl: @Sendable (_ session: String, _ appName: String, _ onStop: @escaping @Sendable (String) -> Void) async -> String?
    public var endCard: @Sendable (_ id: String) -> Void
    public var sessionLabel: @Sendable (_ session: String) -> String?
    /// The owner's "foreground fallback" switch (off by default).
    public var foregroundFallback: @Sendable () -> Bool
    /// One JSON line per action, for the session's log.
    public var log: @Sendable (_ session: String, _ line: String) -> Void

    public init(approve: @escaping @Sendable (String, String, String?) async -> Bool,
                showControl: @escaping @Sendable (String, String, @escaping @Sendable (String) -> Void) async -> String?,
                endCard: @escaping @Sendable (String) -> Void,
                sessionLabel: @escaping @Sendable (String) -> String? = { _ in nil },
                foregroundFallback: @escaping @Sendable () -> Bool = { false },
                log: @escaping @Sendable (String, String) -> Void = { _, _ in }) {
        self.approve = approve; self.showControl = showControl; self.endCard = endCard
        self.sessionLabel = sessionLabel; self.foregroundFallback = foregroundFallback; self.log = log
    }
}

/// A tool result: text, plus a JPEG for screenshots.
public struct CUReply: Sendable {
    public var ok: Bool
    public var text: String
    public var jpeg: Data?

    public static func ok(_ t: String, jpeg: Data? = nil) -> CUReply { CUReply(ok: true, text: t, jpeg: jpeg) }
    public static func fail(_ t: String) -> CUReply { CUReply(ok: false, text: t, jpeg: nil) }
}

/// Background computer use for agents: observe a window (AX tree, per-window capture) and act on it through
/// accessibility actions first and events posted to the app's process second, so the owner's cursor and
/// front app stay theirs. Owner approval per app per session, one agent per app.
///
/// Runs on its own serial queue: AX calls are blocking IPC and must not tie up the cooperative pool.
public actor CUEngine {
    public static let shared = CUEngine()

    private let queue = DispatchSerialQueue(label: "joinerd.computer-use", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var host: CUHost?
    private var control = CUControl()
    private var registries: [pid_t: CURefRegistry] = [:]
    /// The last screenshot's window and mapping, per session and app, for `cu_click` in image pixels.
    private var maps: [String: (window: CGWindowID, map: CUImageMap)] = [:]
    /// Tests that run without Accessibility set this false to reach the policy checks.
    private let requireAccessibility: Bool

    public init(requireAccessibility: Bool = true) { self.requireAccessibility = requireAccessibility }

    public func setHost(_ h: CUHost?) { host = h }

    // MARK: Targets

    struct Target {
        let app: NSRunningApplication
        var pid: pid_t { app.processIdentifier }
        var key: String { app.bundleIdentifier ?? "pid:\(app.processIdentifier)" }
        var name: String { app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)" }
    }

    static func runningApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited && !$0.isTerminated }
    }

    /// An app by pid, bundle id or name (case-insensitive).
    static func find(_ spec: String) -> NSRunningApplication? {
        let s = spec.trimmingCharacters(in: .whitespaces)
        let apps = runningApps()
        if let pid = Int32(s) { return apps.first { $0.processIdentifier == pid } }
        if let a = apps.first(where: { $0.bundleIdentifier?.caseInsensitiveCompare(s) == .orderedSame }) { return a }
        let bare = s.hasSuffix(".app") ? String(s.dropLast(4)) : s
        return apps.first { $0.localizedName?.caseInsensitiveCompare(bare) == .orderedSame }
            ?? apps.first { $0.bundleURL?.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(bare) == .orderedSame }
    }

    private func label(_ session: String) -> String { host?.sessionLabel(session) ?? "another agent" }

    /// Every check before an agent may touch an app: grants, policy, the owner's approval and the lease.
    private func begin(_ session: String?, _ spec: String?) async throws -> Target {
        guard let session else { throw CUError("Computer use needs an agent session.") }
        if requireAccessibility, !CUPermissions.accessibilityAsking { throw CUError(CUPermissions.missingAccessibility) }
        guard let spec, !spec.isEmpty else { throw CUError("Name the app: its name, bundle id or pid from cu_apps.") }
        guard let app = Self.find(spec) else {
            throw CUError("No running app matches '\(spec)'. Call cu_apps to list them, or cu_launch to start one.")
        }
        let t = Target(app: app)
        try await authorize(session, key: t.key, name: t.name, bundleID: app.bundleIdentifier, pid: t.pid)
        return t
    }

    private func authorize(_ session: String, key: String, name: String, bundleID: String?, pid: pid_t) async throws {
        if let why = CUPolicy.refusal(bundleID: bundleID, pid: pid) { throw CUError(why) }
        switch control.decision(session: session, app: key) {
        case .denied:
            throw CUError("The owner denied control of \(name) for this session. Don't ask again; tell the owner what you needed it for.")
        case .unasked:
            guard let host else { throw CUError("Computer use isn't connected to the daemon yet. Try again in a moment.") }
            let allowed = await host.approve(session, name, CUPolicy.sentinel(bundleID: bundleID)?.warning)
            // A second call may have recorded an answer while this one waited.
            if control.decision(session: session, app: key) == .unasked { control.record(session: session, app: key, allowed: allowed) }
            guard control.decision(session: session, app: key) == .allowed else {
                throw CUError("The owner didn't allow control of \(name) (denied, dismissed or no answer in time). Tell the owner what you need it for, or do the task another way.")
            }
        case .allowed: break
        }
        switch control.acquire(session: session, app: key, appName: name) {
        case .acquired(let fresh):
            if fresh, let host {
                let card = await host.showControl(session, name) { [weak self] cardID in
                    Task { await self?.ownerStopped(app: key, cardID: cardID) }
                }
                if control.lease(app: key)?.session == session { control.setCard(card, app: key) }
                else if let card { host.endCard(card) }
                log(session, ["event": "lease", "app": name])
            }
        case .heldBy(let other):
            throw CUError("\(name) is being controlled by \(label(other)). One agent per app: wait for it to finish (it calls cu_release), or use another app.")
        case .notApproved:
            throw CUError("Control of \(name) isn't approved for this session.")
        }
    }

    // MARK: Lifecycle

    /// The status card went: the owner pressed Stop or dismissed it. A card the engine ended itself no longer
    /// matches a lease and is ignored.
    func ownerStopped(app: String, cardID: String) {
        guard control.lease(app: app)?.cardID == cardID else { return }
        let hit = control.stop(app: app)
        for l in hit { log(l.session, ["event": "stopped by owner", "app": l.appName]) }
    }

    /// The Mac app's Stop Computer Use: every lease and approval goes; agents must ask again.
    @discardableResult
    public func stopAll() -> Int {
        let hit = control.stop()
        for l in hit {
            if let c = l.cardID { host?.endCard(c) }
            log(l.session, ["event": "stopped by owner", "app": l.appName])
        }
        return hit.count
    }

    public func release(session: String, app spec: String?) -> CUReply {
        let key = spec.flatMap { Self.find($0) }.map { $0.bundleIdentifier ?? "pid:\($0.processIdentifier)" }
        if spec != nil, key == nil { return .fail("No running app matches '\(spec ?? "")'.") }
        let gone = control.release(session: session, app: key)
        for l in gone {
            if let c = l.cardID { host?.endCard(c) }
            log(session, ["event": "release", "app": l.appName])
        }
        maps = maps.filter { !$0.key.hasPrefix(session + "|") }
        return .ok(gone.isEmpty ? "You weren't controlling \(spec ?? "any app")." : "Released " + gone.map(\.appName).joined(separator: ", ") + ".")
    }

    public func sessionEnded(_ session: String) {
        for l in control.sessionEnded(session) { if let c = l.cardID { host?.endCard(c) } }
        maps = maps.filter { !$0.key.hasPrefix(session + "|") }
    }

    /// Who controls what, for the Mac app's menu and tests.
    public func holders() -> [(app: String, session: String)] {
        control.leases.values.map { ($0.appName, $0.session) }.sorted { $0.app < $1.app }
    }

    // MARK: Logging

    private func log(_ session: String, _ fields: [String: Any]) {
        var f = fields
        f["t"] = ISO8601DateFormatter().string(from: .now)
        guard let d = try? JSONSerialization.data(withJSONObject: f, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        host?.log(session, String(decoding: d, as: UTF8.self))
    }

    // MARK: Observe

    public func apps(session: String?) -> CUReply {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let screen = CUPermissions.screenRecording
        var lines: [String] = []
        for app in Self.runningApps() where app.activationPolicy == .regular {
            let t = Target(app: app)
            var flags: [String] = []
            if app.processIdentifier == front { flags.append("front (the owner's)") }
            if app.isHidden { flags.append("hidden") }
            if CUPolicy.refusal(bundleID: app.bundleIdentifier, pid: t.pid) != nil { flags.append("not allowed") }
            else if let s = CUPolicy.sentinel(bundleID: app.bundleIdentifier) { flags.append("sensitive: \(s.rawValue)") }
            if let l = control.lease(app: t.key) { flags.append(l.session == session ? "yours" : "held by \(label(l.session))") }
            if let session, control.decision(session: session, app: t.key) == .allowed { flags.append("approved") }
            let windows = CUCapture.windows(pid: t.pid)
            // Window titles can be private (mail subjects, document names): only for apps this session may use.
            let approved = session.map { control.decision(session: $0, app: t.key) == .allowed } ?? false
            let count = windows.isEmpty ? "" : ", \(windows.count) window\(windows.count == 1 ? "" : "s")"
            lines.append("\(t.name) (\(app.bundleIdentifier ?? "no bundle id")) pid \(t.pid)\(approved ? "" : count)" + (flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"))
            guard approved else { continue }
            for w in windows.prefix(8) {
                let title = w.title ?? (screen ? "(untitled)" : "(title needs \(DaemonAccess.Panes.screenShort))")
                lines.append("  window \(w.id) \"\(CUTreeText.clip(title))\" \(Int(w.frame.width))x\(Int(w.frame.height))" + (w.onScreen ? "" : " off-screen"))
            }
        }
        var notes = ["Approval is per app per session: the first cu_ call on an app asks the owner. Window details show once an app is approved."]
        if !CUPermissions.accessibility { notes.append(CUPermissions.missingAccessibility) }
        return .ok(lines.joined(separator: "\n") + "\n\n" + notes.joined(separator: " "))
    }

    /// The AX window to work in and its CGWindow: by id or title, else the app's focused or main window.
    private func window(_ t: Target, spec: String?) throws -> (ax: AXUIElement?, cg: CUWindow?) {
        let appEl = CUAX.app(t.pid)
        let cgs = CUCapture.windows(pid: t.pid)
        let axs = CUAX.elements(appEl, kAXWindowsAttribute)
        if let spec, !spec.isEmpty {
            if let id = UInt32(spec) {
                guard let cg = cgs.first(where: { $0.id == id }) else { throw CUError("\(t.name) has no window \(spec). See cu_apps.") }
                let ax = axs.first { CUCapture.match(axFrame: CUAX.frame($0), axTitle: nil, in: [cg]) != nil }
                return (ax, cg)
            }
            guard let ax = axs.first(where: { CUAX.string($0, kAXTitleAttribute)?.localizedCaseInsensitiveContains(spec) == true }) else {
                throw CUError("\(t.name) has no window titled like '\(spec)'. Windows: " + axs.compactMap { CUAX.string($0, kAXTitleAttribute) }.joined(separator: ", "))
            }
            return (ax, CUCapture.match(axFrame: CUAX.frame(ax), axTitle: CUAX.string(ax, kAXTitleAttribute), in: cgs))
        }
        let ax = CUAX.element(appEl, kAXFocusedWindowAttribute) ?? CUAX.element(appEl, kAXMainWindowAttribute) ?? axs.first
        let cg = ax.flatMap { CUCapture.match(axFrame: CUAX.frame($0), axTitle: CUAX.string($0, kAXTitleAttribute), in: cgs) } ?? cgs.first
        return (ax, cg)
    }

    private func registry(_ pid: pid_t) -> CURefRegistry {
        if let r = registries[pid] { return r }
        // Forget apps that quit.
        let alive = Set(Self.runningApps().map(\.processIdentifier))
        registries = registries.filter { alive.contains($0.key) }
        let r = CURefRegistry()
        registries[pid] = r
        return r
    }

    private func element(_ t: Target, ref: String) throws -> AXUIElement {
        guard let e = registry(t.pid).element(ref) else {
            throw CUError("Unknown ref \(ref) for \(t.name). Refs come from cu_snapshot of this app; take a new one.")
        }
        guard CUAX.string(e, kAXRoleAttribute) != nil else {
            throw CUError("Element \(ref) is gone from \(t.name). Take a new cu_snapshot.")
        }
        return e
    }

    public func snapshot(session: String?, app: String?, window wspec: String?, ref: String?, scope: String?, maxLines: Int?) async -> CUReply {
        do {
            let t = try await begin(session, app)
            let reg = registry(t.pid)
            let appEl = CUAX.app(t.pid)
            let (ax, cg) = try window(t, spec: wspec)
            let origin = (ax.flatMap(CUAX.frame) ?? cg?.frame ?? .zero).origin
            let root: AXUIElement
            var header: String
            if let ref {
                root = try element(t, ref: ref)
                header = "\(t.name), subtree of \(ref)."
            } else if scope == "menubar" {
                guard let mb = CUAX.element(appEl, kAXMenuBarAttribute) else { return .fail("\(t.name) has no menu bar in the accessibility tree.") }
                root = mb
                header = "\(t.name) menu bar. Prefer cu_menu with a path, such as [\"File\", \"New\"]."
            } else if scope == "app" {
                root = appEl
                header = "\(t.name), all windows."
            } else {
                guard let ax else {
                    return .fail("\(t.name) has no window in the accessibility tree" + (cg != nil ? " (it may be on another Space or minimized; cu_screenshot can still capture it)." : ". Open one with cu_menu, such as [\"File\", \"New\"]."))
                }
                root = ax
                let title = CUAX.string(ax, kAXTitleAttribute) ?? "untitled"
                header = "\(t.name), window \"\(CUTreeText.clip(title))\"" + (cg.map { " (id \($0.id), \(Int($0.frame.width))x\(Int($0.frame.height)) pt)" } ?? "") + "."
            }
            let tree = CUAX.snapshot(root, origin: origin, refs: reg)
            var text = header + " Frames are in points from the window's top-left. Act on refs with cu_click, cu_type and cu_scroll.\n"
            if let f = CUAX.element(appEl, kAXFocusedUIElementAttribute) {
                text += "Focused: " + CUTreeText.line(CUAX.snapshot(f, origin: origin, refs: reg, limits: .init(maxDepth: 0, maxNodes: 1))) + "\n"
            }
            text += CUTreeText.render(tree, maxLines: min(max(maxLines ?? 600, 50), 2_000))
            log(session ?? "", ["tool": "cu_snapshot", "app": t.name])
            return .ok(text)
        } catch { return .fail("\(error)") }
    }

    public func screenshot(session: String?, app: String?, window wspec: String?) async -> CUReply {
        do {
            let t = try await begin(session, app)
            guard CUPermissions.screenRecording else { return .fail(CUPermissions.missingScreenRecording) }
            let (_, cgw) = try window(t, spec: wspec)
            guard let cg = cgw else { return .fail("\(t.name) has no window to capture. Open one first (cu_menu [\"File\", \"New\"]).") }
            let map = CUImageMap(windowFrame: cg.frame, pixelScale: Self.pixelScale(at: cg.frame))
            let jpeg = try await CUCapture.capture(windowID: cg.id, map: map)
            maps[(session ?? "") + "|\(t.pid)"] = (cg.id, map)
            log(session ?? "", ["tool": "cu_screenshot", "app": t.name, "window": Int(cg.id)])
            let k = String(format: "%.2f", map.scaleX)
            return .ok("\(t.name) window \(cg.id) \"\(CUTreeText.clip(cg.title ?? ""))\", \(map.imageWidth)x\(map.imageHeight) px (1 px = \(k) pt). "
                       + "cu_click x/y take these pixels. Prefer refs from cu_snapshot when the element is in the tree.", jpeg: jpeg)
        } catch { return .fail("\(error)") }
    }

    /// Backing scale of the display under the window's center (2 on Retina).
    static func pixelScale(at frame: CGRect) -> CGFloat {
        var id: CGDirectDisplayID = 0, count: UInt32 = 0
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard CGGetDisplaysWithPoint(center, 1, &id, &count) == .success, count > 0,
              let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 2 }
        return CGFloat(mode.pixelWidth) / CGFloat(mode.width)
    }

    // MARK: Verification

    struct Digest: Equatable {
        var focused: String?
        var windows: [String]
        var target: String?
        var front: pid_t?
        var mouse: CGPoint?
    }

    private func digest(_ t: Target, target: AXUIElement?) -> Digest {
        let appEl = CUAX.app(t.pid)
        let reg = registry(t.pid)
        func line(_ e: AXUIElement) -> String {
            CUTreeText.line(CUAX.snapshot(e, origin: .zero, refs: reg, limits: .init(maxDepth: 0, maxNodes: 1)))
                .replacingOccurrences(of: #" @-?\d+,-?\d+ \d+x\d+"#, with: "", options: .regularExpression)
        }
        return Digest(focused: CUAX.element(appEl, kAXFocusedUIElementAttribute).map(line),
                      windows: CUAX.elements(appEl, kAXWindowsAttribute).map { CUAX.string($0, kAXTitleAttribute) ?? "untitled" },
                      target: target.flatMap { CUAX.string($0, kAXRoleAttribute) == nil ? nil : line($0) },
                      front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      mouse: CGEvent(source: nil)?.location)
    }

    /// Waits for the app to report a change (or 0.6 s), then says what changed.
    private func verify(_ t: Target, before: Digest, target: AXUIElement?, foreground: Bool = false) async -> String {
        _ = await CUWatcher.wait(pid: t.pid, timeout: 0.6, onlyAfterChange: true) { true }
        let after = digest(t, target: target)
        var changes: [String] = []
        if before.target != nil, after.target == nil { changes.append("the element is gone") }
        else if before.target != after.target, let a = after.target { changes.append("element now: \(a)") }
        if before.focused != after.focused { changes.append("focus: \(after.focused ?? "none")") }
        if before.windows != after.windows {
            changes.append(after.windows.isEmpty ? "no windows open" : "windows: " + after.windows.map { "\"\(CUTreeText.clip($0))\"" }.joined(separator: ", "))
        }
        var text = changes.isEmpty ? "No change showed in the accessibility tree yet; check with cu_snapshot or cu_screenshot."
                                   : "Changed: " + changes.joined(separator: "; ") + "."
        if !foreground {
            if before.front != after.front, after.front == t.pid {
                text += " Warning: \(t.name) came to the front; the app activated itself."
            }
            if let b = before.mouse, let a = after.mouse, hypot(a.x - b.x, a.y - b.y) > 0.5, after.front == t.pid {
                text += " The pointer moved during the action."
            }
        }
        return text
    }

    // MARK: Act

    public func click(session: String?, app: String?, ref: String?, x: Double?, y: Double?, space: String?,
                      button: String?, count: Int?, window wspec: String?, foreground: Bool) async -> CUReply {
        do {
            let t = try await begin(session, app)
            let right = button == "right"
            let n = max(1, min(count ?? 1, 3))
            if let ref {
                let e = try element(t, ref: ref)
                let actions = CUAX.actions(e)
                let wanted = right ? ["AXShowMenu"] : n == 1 ? ["AXPress", "AXConfirm", "AXPick", "AXOpen"] : ["AXOpen"]
                if let action = wanted.first(where: actions.contains) {
                    let before = digest(t, target: e)
                    let err = CUAX.perform(e, action)
                    guard err == .success else { return .fail("\(action) on \(ref) failed: \(CUAX.describe(err)).") }
                    log(session ?? "", ["tool": "cu_click", "app": t.name, "ref": ref, "via": action])
                    return .ok("\(action) on \(ref). " + (await verify(t, before: before, target: e)))
                }
                // No matching action: click its center with events.
                guard let f = CUAX.frame(e), f.width > 0 else { return .fail("\(ref) has no action for that click and no frame to click.") }
                let (_, cg) = try window(t, spec: wspec)
                return await eventClick(t, session: session, at: CGPoint(x: f.midX, y: f.midY), window: cg?.id, right: right,
                                        count: n, target: e, foreground: foreground, what: "\(ref) (no AX action, clicked its center)")
            }
            guard let x, let y else { return .fail("Give a ref from cu_snapshot, or x and y.") }
            let point: CGPoint
            var windowID: CGWindowID?
            if space == "window" {
                let (_, cg) = try window(t, spec: wspec)
                guard let cg, let p = CUImageMap(windowFrame: cg.frame, imageWidth: 1, imageHeight: 1).screenPoint(windowX: x, windowY: y) else {
                    return .fail("That point is outside \(t.name)'s window.")
                }
                point = p; windowID = cg.id
            } else {
                guard let m = maps[(session ?? "") + "|\(t.pid)"] else {
                    return .fail("x and y are screenshot pixels: take cu_screenshot of \(t.name) first, or pass space \"window\" for window points.")
                }
                guard let p = m.map.screenPoint(imageX: x, imageY: y) else {
                    return .fail("(\(Int(x)), \(Int(y))) is outside the last screenshot (\(m.map.imageWidth)x\(m.map.imageHeight)).")
                }
                point = p; windowID = m.window
            }
            // An element with a press action at that point: press it, which never needs the pointer.
            var hit: AXUIElement?
            if AXUIElementCopyElementAtPosition(CUAX.app(t.pid), Float(point.x), Float(point.y), &hit) == .success,
               let e = hit, !right, n == 1, CUAX.pid(e) == t.pid, CUAX.actions(e).contains("AXPress") {
                let ref = registry(t.pid).ref(for: e)
                let before = digest(t, target: e)
                let err = CUAX.perform(e, "AXPress")
                if err == .success {
                    log(session ?? "", ["tool": "cu_click", "app": t.name, "ref": ref, "via": "AXPress at point"])
                    return .ok("Pressed \(ref) (\(CUTreeText.roleName(CUAX.role(e)))\(CUAX.label(e).map { " \"\(CUTreeText.clip($0))\"" } ?? "")) at that point. "
                               + (await verify(t, before: before, target: e)))
                }
            }
            return await eventClick(t, session: session, at: point, window: windowID, right: right, count: n,
                                    target: hit, foreground: foreground, what: "(\(Int(x)), \(Int(y)))")
        } catch { return .fail("\(error)") }
    }

    private func eventClick(_ t: Target, session: String?, at p: CGPoint, window: CGWindowID?, right: Bool, count: Int,
                            target: AXUIElement?, foreground: Bool, what: String) async -> CUReply {
        let before = digest(t, target: target)
        if foreground {
            guard host?.foregroundFallback() == true else {
                return .fail("The foreground fallback is off. The owner can turn it on in Settings > Harnesses > Agent capabilities; until then, use refs, cu_menu or cu_key.")
            }
            await CUEvents.foregroundClick(pid: t.pid, at: p, right: right, count: count)
            log(session ?? "", ["tool": "cu_click", "app": t.name, "at": what, "via": "foreground"])
            return .ok("Clicked \(what) in the foreground (the owner's fallback); the pointer and front app were put back. "
                       + (await verify(t, before: before, target: target, foreground: true)))
        }
        CUEvents.click(pid: t.pid, at: p, windowID: window, right: right, count: count)
        log(session ?? "", ["tool": "cu_click", "app": t.name, "at": what, "via": "events to pid"])
        return .ok("Clicked \(what) with events sent to \(t.name) only. " + (await verify(t, before: before, target: target))
                   + " If nothing happened, the app may ignore background clicks: use a ref, cu_menu or cu_key.")
    }

    public func type(session: String?, app: String?, text: String, ref: String?, replace: Bool, submit: Bool) async -> CUReply {
        do {
            let t = try await begin(session, app)
            let appEl = CUAX.app(t.pid)
            var target: AXUIElement?
            if let ref {
                let e = try element(t, ref: ref)
                target = e
                if replace, CUAX.isSettable(e, kAXValueAttribute) {
                    let before = digest(t, target: e)
                    let err = CUAX.set(e, kAXValueAttribute, text as CFString)
                    guard err == .success else { return .fail("Setting the value of \(ref) failed: \(CUAX.describe(err)).") }
                    log(session ?? "", ["tool": "cu_type", "app": t.name, "ref": ref, "via": "AXValue", "chars": text.count])
                    let sub = submit ? try submitKey(t, e) : ""
                    return .ok("Set the value of \(ref). \(sub)" + (await verify(t, before: before, target: e)))
                }
                // Focus moves inside the app only; the app doesn't come forward.
                _ = CUAX.set(e, kAXFocusedAttribute, kCFBooleanTrue)
            }
            let focused = target ?? CUAX.element(appEl, kAXFocusedUIElementAttribute)
            let before = digest(t, target: focused)
            var via: String
            if let f = focused, CUAX.isSettable(f, kAXSelectedTextAttribute) {
                if replace, CUAX.isSettable(f, kAXValueAttribute) { _ = CUAX.set(f, kAXValueAttribute, "" as CFString) }
                let err = CUAX.set(f, kAXSelectedTextAttribute, text as CFString)
                guard err == .success else { return .fail("Inserting text failed: \(CUAX.describe(err)).") }
                via = "inserted at the caret through accessibility"
            } else {
                if replace { CUEvents.key(pid: t.pid, CUKeyCombo(keyCode: 0, flags: .maskCommand)) }
                CUEvents.type(pid: t.pid, text)
                via = "typed with key events sent to \(t.name) only"
            }
            let sub = submit ? try submitKey(t, focused) : ""
            log(session ?? "", ["tool": "cu_type", "app": t.name, "ref": ref ?? "focused", "via": via, "chars": text.count])
            return .ok("\(text.count) characters \(via). \(sub)" + (await verify(t, before: before, target: focused)))
        } catch { return .fail("\(error)") }
    }

    /// Return: AXConfirm when the field has it, else a Return key event to the app.
    private func submitKey(_ t: Target, _ e: AXUIElement?) throws -> String {
        if let e, CUAX.actions(e).contains("AXConfirm"), CUAX.perform(e, "AXConfirm") == .success { return "Confirmed (AXConfirm). " }
        CUEvents.key(pid: t.pid, CUKeyCombo(keyCode: 36, flags: []))
        return "Pressed Return. "
    }

    public func key(session: String?, app: String?, keys: String, ref: String?, repeatCount: Int?) async -> CUReply {
        do {
            let t = try await begin(session, app)
            let combo: CUKeyCombo
            switch CUKeyCombo.parse(keys) {
            case .success(let c): combo = c
            case .failure(let e): return .fail(e.message)
            }
            var target: AXUIElement?
            if let ref {
                let e = try element(t, ref: ref)
                _ = CUAX.set(e, kAXFocusedAttribute, kCFBooleanTrue)
                target = e
            }
            let focused = target ?? CUAX.element(CUAX.app(t.pid), kAXFocusedUIElementAttribute)
            let before = digest(t, target: focused)
            for _ in 0..<max(1, min(repeatCount ?? 1, 50)) { CUEvents.key(pid: t.pid, combo) }
            log(session ?? "", ["tool": "cu_key", "app": t.name, "keys": keys])
            var text = "Sent \(keys) to \(t.name) only. " + (await verify(t, before: before, target: focused))
            if !combo.flags.isDisjoint(with: [.maskCommand]) { text += " For menu shortcuts, cu_menu is more reliable in the background." }
            return .ok(text)
        } catch { return .fail("\(error)") }
    }

    public func scroll(session: String?, app: String?, ref: String?, x: Double?, y: Double?, direction: String, amount: Double?) async -> CUReply {
        do {
            let t = try await begin(session, app)
            let pages = max(0.1, min(amount ?? 1, 20))
            let vertical = direction == "up" || direction == "down"
            let sign: Double = direction == "down" || direction == "right" ? 1 : -1
            var start: AXUIElement? = try ref.map { try element(t, ref: $0) }
            if start == nil, let ax = try window(t, spec: nil).ax {
                start = CUAX.find(in: ax) { CUAX.role($0) == kAXScrollAreaRole as String }
            }
            // Accessibility first: move the scroll area's scroll bar by whole pages.
            if let area = start.flatMap(Self.scrollArea), let bar = CUAX.element(area, vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute),
               CUAX.isSettable(bar, kAXValueAttribute), let value = (CUAX.attr(bar, kAXValueAttribute) as? NSNumber)?.doubleValue,
               let visible = CUAX.frame(area), let content = CUAX.children(area).compactMap(CUAX.frame).max(by: { $0.height * $0.width < $1.height * $1.width }) {
                let span = vertical ? (content.height - visible.height) : (content.width - visible.width)
                guard span > 1 else { return .ok("Nothing to scroll: the content fits.") }
                let page = (vertical ? visible.height : visible.width) * 0.9
                let next = min(1, max(0, value + sign * pages * page / span))
                let err = CUAX.set(bar, kAXValueAttribute, NSNumber(value: next))
                if err == .success {
                    log(session ?? "", ["tool": "cu_scroll", "app": t.name, "via": "scroll bar", "direction": direction])
                    return .ok("Scrolled \(direction) \(pages) page(s) through the scroll bar (now at \(Int(next * 100))%).")
                }
            }
            // Events: a pixel scroll at the element, the point, or the window's center.
            let (_, cg) = try window(t, spec: nil)
            var p: CGPoint?
            if let s = start, let f = CUAX.frame(s) { p = CGPoint(x: f.midX, y: f.midY) }
            if let x, let y, let m = maps[(session ?? "") + "|\(t.pid)"] { p = m.map.screenPoint(imageX: x, imageY: y) }
            guard let at = p ?? cg.map({ CGPoint(x: $0.frame.midX, y: $0.frame.midY) }) else { return .fail("No window to scroll in.") }
            let px = Int32(sign * pages * 400)
            CUEvents.scroll(pid: t.pid, at: at, windowID: cg?.id, dx: vertical ? 0 : px, dy: vertical ? px : 0)
            log(session ?? "", ["tool": "cu_scroll", "app": t.name, "via": "events to pid", "direction": direction])
            return .ok("Sent a scroll \(direction) to \(t.name) only. Check with cu_snapshot or cu_screenshot.")
        } catch { return .fail("\(error)") }
    }

    /// The element itself when it's a scroll area, else its nearest scroll area ancestor.
    static func scrollArea(_ e: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = e
        for _ in 0..<12 {
            guard let c = cur else { return nil }
            if CUAX.role(c) == kAXScrollAreaRole as String { return c }
            cur = CUAX.element(c, kAXParentAttribute)
        }
        return nil
    }

    public func menu(session: String?, app: String?, path: [String]) async -> CUReply {
        do {
            let t = try await begin(session, app)
            guard !path.isEmpty else { return .fail("Give the menu path, such as [\"File\", \"New\"].") }
            let found = CUAX.menuItem(app: CUAX.app(t.pid), path: path)
            guard let item = found.item else {
                return .fail("No menu item '\(found.missing ?? "")' in \(t.name). Available there: \(found.available.filter { !$0.isEmpty }.joined(separator: ", ")).")
            }
            // An app in the background doesn't revalidate its menus, so AXEnabled can be stale: press anyway.
            let before = digest(t, target: nil)
            let err = CUAX.perform(item, "AXPress")
            guard err == .success else { return .fail("Pressing \(path.joined(separator: " > ")) failed: \(CUAX.describe(err)).") }
            log(session ?? "", ["tool": "cu_menu", "app": t.name, "path": path.joined(separator: " > ")])
            var text = "Chose \(path.joined(separator: " > ")) in \(t.name). " + (await verify(t, before: before, target: nil))
            if text.contains("No change showed") {
                // Responder-chain commands need a key window, which an app in the background doesn't have.
                text += " Commands that act on the front window or selection (Close, Select All, Bold) may not reach an app in the background: use the window's own controls by ref (its close button, a toolbar checkbox) or cu_type."
            }
            return .ok(text)
        } catch { return .fail("\(error)") }
    }

    public func waitFor(session: String?, app: String?, text: String?, ref: String?, gone: Bool, timeout: Double?) async -> CUReply {
        do {
            let t = try await begin(session, app)
            let seconds = max(0.5, min(timeout ?? 10, 60))
            let pid = t.pid
            let check: @Sendable () -> Bool
            let what: String
            if let ref {
                let box = CUElementBox(try element(t, ref: ref))
                let wantText = text
                check = {
                    let alive = CUAX.string(box.element, kAXRoleAttribute) != nil
                    if gone { return !alive }
                    guard alive, let wantText else { return alive }
                    return CUAX.containsText(wantText, in: box.element)
                }
                what = gone ? "\(ref) to go away" : text.map { "'\($0)' in \(ref)" } ?? "\(ref)"
            } else if let text {
                check = {
                    let found = CUAX.containsText(text, in: CUAX.app(pid))
                    return gone ? !found : found
                }
                what = gone ? "'\(text)' to disappear" : "'\(text)' to appear"
            } else {
                return .fail("Give text to wait for, or a ref (with gone true to wait for it to close).")
            }
            let start = Date()
            let ok = await CUWatcher.wait(pid: pid, timeout: seconds, check: check)
            log(session ?? "", ["tool": "cu_wait_for", "app": t.name, "what": what, "ok": ok])
            let took = String(format: "%.1f", Date().timeIntervalSince(start))
            return ok ? .ok("Done waiting for \(what) after \(took) s.")
                      : .fail("Timed out after \(Int(seconds)) s waiting for \(what). Take a cu_snapshot to see the current state.")
        } catch { return .fail("\(error)") }
    }

    /// Starts an app, or shows it if running, without bringing it to the front.
    /// `arguments` go to a freshly started app only (tests pass `-ApplePersistenceIgnoreState YES`).
    public func launch(session: String?, app spec: String, documentPath: String?, arguments: [String] = []) async -> CUReply {
        guard let session else { return .fail("Computer use needs an agent session.") }
        if requireAccessibility, !CUPermissions.accessibilityAsking { return .fail(CUPermissions.missingAccessibility) }
        if let running = Self.find(spec) {
            do {
                let t = Target(app: running)
                try await authorize(session, key: t.key, name: t.name, bundleID: running.bundleIdentifier, pid: t.pid)
                if running.isHidden { running.unhide() }
                if let documentPath { try await open(documentPath, with: running.bundleURL) }
                log(session, ["tool": "cu_launch", "app": t.name, "already": true])
                return .ok("\(t.name) is running (pid \(t.pid)) and stays in the background. Next: cu_snapshot.")
            } catch { return .fail("\(error)") }
        }
        guard let url = Self.appURL(spec), let bundle = Bundle(url: url) else {
            return .fail("No app named '\(spec)' found in /Applications or /System/Applications. Use its exact name or bundle id.")
        }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? url.deletingPathExtension().lastPathComponent
        let bundleID = bundle.bundleIdentifier
        do {
            if let why = CUPolicy.refusal(bundleID: bundleID, pid: -1) { throw CUError(why) }
            try await authorize(session, key: bundleID ?? url.path, name: name, bundleID: bundleID, pid: -1)
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.addsToRecentItems = false
            cfg.arguments = arguments
            let app: NSRunningApplication
            if let documentPath {
                app = try await NSWorkspace.shared.open([URL(fileURLWithPath: documentPath)], withApplicationAt: url, configuration: cfg)
            } else {
                app = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            }
            log(session, ["tool": "cu_launch", "app": name])
            let pid = app.processIdentifier
            _ = await CUWatcher.wait(pid: pid, timeout: 3) { !CUAX.elements(CUAX.app(pid), kAXWindowsAttribute).isEmpty }
            return .ok("Started \(name) (pid \(pid)) in the background. Some apps open a file panel at launch; cu_snapshot shows what is open.")
        } catch { return .fail("\(error)") }
    }

    private func open(_ path: String, with appURL: URL?) async throws {
        guard let appURL else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        _ = try await NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: cfg)
    }

    static func appURL(_ spec: String) -> URL? {
        if spec.contains("."), !spec.hasSuffix(".app"), let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: spec) { return u }
        if spec.hasPrefix("/"), FileManager.default.fileExists(atPath: spec) { return URL(fileURLWithPath: spec) }
        let name = spec.hasSuffix(".app") ? spec : spec + ".app"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "\(home)/Applications"] {
            let p = "\(dir)/\(name)"
            if FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }
}

/// Carries one element into the watcher's thread. AX handles are thread safe; the type just isn't marked.
final class CUElementBox: @unchecked Sendable {
    let element: AXUIElement
    init(_ e: AXUIElement) { element = e }
}
