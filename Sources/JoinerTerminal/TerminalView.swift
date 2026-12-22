import SwiftUI
import AppKit
import GhosttyTerminal
import JoinerProtocol

/// A Ghostty (libghostty, Metal) terminal running `attachCommand`.
/// The surface is created when the view enters a window and freed when SwiftUI drops it.
public struct TerminalView: NSViewRepresentable {
    public let sessionID: SessionID
    /// Command the surface runs, e.g. ["/path/to/joiner", "attach", sessionID].
    public let attachCommand: [String]
    /// False when the view is offscreen or its window is occluded; rendering pauses.
    public var isVisible: Bool
    /// Called on the main actor when the program sets the terminal title.
    public var onTitleChange: (@MainActor (String) -> Void)?
    /// Called on the main actor when the child process exits (or the surface closes).
    public var onExit: (@MainActor () -> Void)?
    /// Extra environment for the child process.
    public var environment: [String: String]
    public var workingDirectory: String?
    /// Where relative paths in the output resolve on ⌘-click (the agent's folder).
    public var linkDirectory: String?
    /// The link under the pointer while ⌘ is held, nil when there is none.
    public var onHoverLink: (@MainActor (String?) -> Void)?
    /// Asks what a click on the screen points at. Nil: only what the terminal can tell by itself.
    public var resolveLink: LinkResolving?
    /// Opens a page in the app instead of the browser.
    public var openInApp: (@MainActor (URL) -> Void)?
    /// Where the surface waits while no view shows it. Nil: it's freed when the view goes away.
    public var surfaces: TerminalSurfaceCache?
    /// The surface's key in `surfaces`: a view with the same key shows the same surface.
    public var surfaceKey: String?
    /// Each new value moves keyboard focus to this terminal while it's visible.
    public var focusRequest: Int?
    /// The newest turn's id (from the harness's hooks). Each new value marks a turn on the scroll
    /// strip at the cursor's row, for ⌘↑ and ⌘↓.
    public var turnStart: String?
    /// For harnesses without turn hooks: whether the agent is in a turn (working, or waiting on the
    /// person mid-turn). Each change from false to true marks a turn. Ignored once `turnStart` is set.
    public var turnActive: Bool?

    public init(sessionID: SessionID, attachCommand: [String], isVisible: Bool = true) {
        self.sessionID = sessionID; self.attachCommand = attachCommand; self.isVisible = isVisible
        self.onTitleChange = nil; self.onExit = nil; self.environment = [:]; self.workingDirectory = nil
        self.linkDirectory = nil; self.onHoverLink = nil; self.resolveLink = nil; self.openInApp = nil
        self.surfaces = nil; self.surfaceKey = nil; self.focusRequest = nil
        self.turnStart = nil; self.turnActive = nil
    }

    /// Keeps the surface in `cache` under `key` when the view goes away, and reuses it from there.
    public func kept(in cache: TerminalSurfaceCache, key: String) -> TerminalView {
        var copy = self; copy.surfaces = cache; copy.surfaceKey = key; return copy
    }

    public func focusRequest(_ token: Int?) -> TerminalView {
        var copy = self; copy.focusRequest = token; return copy
    }

    public func turnStart(_ id: String?) -> TerminalView {
        var copy = self; copy.turnStart = id; return copy
    }

    public func turnActive(_ active: Bool?) -> TerminalView {
        var copy = self; copy.turnActive = active; return copy
    }

    public func onTitleChange(_ action: @escaping @MainActor (String) -> Void) -> TerminalView {
        var copy = self; copy.onTitleChange = action; return copy
    }

    public func onExit(_ action: @escaping @MainActor () -> Void) -> TerminalView {
        var copy = self; copy.onExit = action; return copy
    }

    public func environment(_ env: [String: String]) -> TerminalView {
        var copy = self; copy.environment = env; return copy
    }

    public func workingDirectory(_ path: String?) -> TerminalView {
        var copy = self; copy.workingDirectory = path; return copy
    }

    public func linkDirectory(_ path: String?) -> TerminalView {
        var copy = self; copy.linkDirectory = path; return copy
    }

    public func onHoverLink(_ action: @escaping @MainActor (String?) -> Void) -> TerminalView {
        var copy = self; copy.onHoverLink = action; return copy
    }

    public func links(resolve: @escaping LinkResolving, openInApp: @escaping @MainActor (URL) -> Void) -> TerminalView {
        var copy = self; copy.resolveLink = resolve; copy.openInApp = openInApp; return copy
    }

    @MainActor
    public final class Coordinator: TerminalSurfaceTitleDelegate, TerminalSurfaceCloseDelegate,
                                    TerminalSurfaceOpenURLDelegate, TerminalSurfaceHoverLinkDelegate,
                                    TerminalSurfaceLifecycleDelegate, TerminalSurfaceSearchDelegate,
                                    TerminalSurfaceScrollbarDelegate, TerminalSurfaceProgressReportDelegate {
        var onTitleChange: (@MainActor (String) -> Void)?
        var onExit: (@MainActor () -> Void)?
        var onHoverLink: (@MainActor (String?) -> Void)?
        var linkDirectory: String? {
            didSet { chrome?.linkDirectory = linkDirectory }
        }
        weak var view: LinkClickView?
        /// The surface's extras (search, markers, hints); set when the surface is made.
        var chrome: SurfaceChrome?
        var exited = false
        /// The turn signals last seen. The first values only set these: the screen is a replay
        /// then, not a new prompt.
        private var turns: (start: String?, active: Bool?)?

        func apply(_ t: TerminalView) {
            onTitleChange = t.onTitleChange
            onExit = t.onExit
            onHoverLink = t.onHoverLink
            linkDirectory = t.linkDirectory
            chrome?.resolveLink = t.resolveLink
            chrome?.openInApp = t.openInApp
            chrome?.onLinkNote = { [weak self] in self?.onHoverLink?($0) }
            // Only a terminal on screen marks: a kept one coming back can't tell where a turn it
            // missed began.
            if let last = turns, let chrome, chrome.isShown,
               Self.startsTurn(last: last, start: t.turnStart, active: t.turnActive) { chrome.markTurn() }
            turns = (t.turnStart, t.turnActive)
        }

        /// A new turn id, or (with no ids at all) the agent going from idle to a turn.
        nonisolated static func startsTurn(last: (start: String?, active: Bool?), start: String?, active: Bool?) -> Bool {
            if let start { return start != last.start }
            guard last.start == nil, let active, let was = last.active else { return false }
            return active && !was
        }

        func clearCallbacks() {
            onTitleChange = nil; onExit = nil; onHoverLink = nil
        }

        /// ⌘-click on a link or path. Taking it here (instead of Ghostty running `open` from the
        /// app's folder) lets relative paths resolve against the agent's folder.
        public func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
            guard let chrome, let at = chrome.lastClick else {
                if !LinkOpener.open(url, base: linkDirectory) { TerminalSound.beep() }
                return
            }
            // Ghostty calls this from inside its click with the screen locked, and `follow` reads the screen: done
            // here, the main thread waits for itself forever. Next turn of the main actor, the click is over.
            Task { @MainActor in chrome.follow(at: at, reported: url, word: nil, inApp: false) }
        }

        public func terminalDidUpdateHoverLink(_ url: String?) {
            view?.hoverLink = url
            onHoverLink?(url)
            chrome?.hoverChanged(url)
        }

        public func terminalDidAttachSurface(_ surface: TerminalSurface) { chrome?.attach(surface) }
        public func terminalDidDetachSurface() { chrome?.detach() }

        public func terminalDidStartSearch(needle: String?) { chrome?.didStartSearch(needle: needle) }
        public func terminalDidEndSearch() { chrome?.didEndSearch() }
        public func terminalDidUpdateSearchTotal(_ total: Int?) { chrome?.didUpdateSearch(total: total) }
        public func terminalDidUpdateSearchSelected(_ selected: Int?) { chrome?.didUpdateSearch(selected: selected) }

        public func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) { chrome?.didUpdateScrollbar(scrollbar) }

        public func terminalDidReportProgress(state: TerminalProgressState, percent: Int?) {
            chrome?.didReportProgress(state, percent: percent)
        }

        public func terminalDidChangeTitle(_ title: String) {
            if title == TerminalEngine.exitSentinel { terminalDidClose(processAlive: false); return }
            onTitleChange?(title)
        }

        public func terminalDidClose(processAlive: Bool) {
            guard !exited else { return }
            exited = true
            onExit?()
        }
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    private var surfaceOptions: TerminalSurfaceOptions {
        var env = environment
        env["JOINERCODE_SESSION"] = sessionID
        return TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: workingDirectory,
            envVars: env,
            command: TerminalEngine.commandString(attachCommand),
            waitAfterCommand: false
        )
    }

    public func makeNSView(context: Context) -> NSView {
        let host = TerminalHostView(frame: .zero)
        show(in: host, context: context)
        return host
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let host = nsView as? TerminalHostView else { return }
        if let e = host.entry, e.key == surfaceKey ?? sessionID, host.cache === surfaces {
            e.coordinator.apply(self)
            host.setVisible(isVisible)
            host.requestFocus(focusRequest)
        } else if host.entry == nil, let surfaces, let surfaceKey, surfaces.entry(surfaceKey)?.host != nil {
            // Another view took this surface since (the newest view showing a key wins); don't take it back.
            return
        } else {
            show(in: host, context: context)
        }
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        (nsView as? TerminalHostView)?.detach()
    }

    /// Puts this view's surface in `host`: the kept one for `surfaceKey`, or a new one.
    private func show(in host: TerminalHostView, context: Context) {
        host.detach()
        host.cache = surfaces
        let key = surfaceKey ?? sessionID
        let entry: TerminalSurfaceCache.Entry
        if let surfaces, surfaceKey != nil, let kept = surfaces.entry(key) {
            entry = kept
        } else {
            // A coordinator per surface: a kept surface outlives the view that made it.
            let coordinator = surfaces == nil ? context.coordinator : Coordinator()
            entry = TerminalSurfaceCache.Entry(key: key, chrome: makeSurface(coordinator), coordinator: coordinator)
            if let surfaces, surfaceKey != nil { surfaces.insert(entry) }
        }
        entry.coordinator.apply(self)
        host.show(entry, visible: isVisible)
        host.requestFocus(focusRequest)
    }

    private func makeSurface(_ coordinator: Coordinator) -> SurfaceChrome {
        let view = LinkClickView(frame: .zero)
        coordinator.view = view
        let chrome = SurfaceChrome(view: view, sessionID: sessionID)
        coordinator.chrome = chrome
        view.delegate = coordinator
        view.controller = TerminalEngine.controller
        view.configuration = surfaceOptions
        view.setSurfaceVisible(isVisible)
        return chrome
    }
}

/// Equal when nothing that reaches the surface changed. The callbacks are left out (closures can't be
/// compared), so a parent redrawing with new closures but the same values doesn't touch the
/// terminal; the coordinator picks up new closures whenever anything else changes.
extension TerminalView: @MainActor Equatable {
    public static func == (a: TerminalView, b: TerminalView) -> Bool {
        a.sessionID == b.sessionID && a.attachCommand == b.attachCommand && a.isVisible == b.isVisible
            && a.linkDirectory == b.linkDirectory && a.environment == b.environment
            && a.workingDirectory == b.workingDirectory && a.surfaceKey == b.surfaceKey
            && a.surfaces === b.surfaces && a.focusRequest == b.focusRequest
            && a.turnStart == b.turnStart && a.turnActive == b.turnActive
    }
}

/// Frees dropped surfaces without hanging the main thread.
///
/// `ghostty_surface_free` joins the surface's IO threads on the calling thread. Ghostty's pty reader
/// pushes title and pwd messages into the app mailbox and blocks, without a timeout, when it's
/// full, and only `ghostty_app_tick` on the main thread drains it. An agent redrawing its title
/// under a backlog of output fills the mailbox during the join and both sides wait forever (seen as
/// a beachball). So first hang up the pty's process group so output stops, keep ticking the app
/// until the reader has gone quiet, and only then free the surface.
@MainActor
public enum SurfaceRetirement {
    /// Surfaces handed over but not freed yet.
    public static var pending: Int { retiring.count }
    /// Surfaces freed so far.
    public private(set) static var freed = 0

    static let quietPeriod: Duration = .milliseconds(150)
    static let maxDrain: Duration = .seconds(5)
    static let tickInterval: Duration = .milliseconds(4)
    private struct Retiring {
        let view: GhosttyTerminal.TerminalView
        let watcher: Watcher
        let start: ContinuousClock.Instant
    }
    private static var retiring: [ObjectIdentifier: Retiring] = [:]
    /// One drain for every retiring surface, so several at once (a project switch) share one tick loop.
    private static var drain: Task<Void, Never>?

    /// Notes when the reader last delivered something, so the drain can stop once it's done.
    private final class Watcher: TerminalSurfaceTitleDelegate {
        var lastActivity = ContinuousClock.now
        func terminalDidChangeTitle(_ title: String) { lastActivity = .now }
    }

    static func retire(_ view: GhosttyTerminal.TerminalView) {
        let key = ObjectIdentifier(view)
        guard retiring[key] == nil else { return }
        let watcher = Watcher()
        view.delegate = watcher
        hangUp(view.foregroundPid)
        retiring[key] = Retiring(view: view, watcher: watcher, start: .now)
        if drain == nil { drain = Task { @MainActor in await runDrain() } }
    }

    private static func runDrain() async {
        while !retiring.isEmpty {
            TerminalEngine.controller.tick()
            let now = ContinuousClock.now
            let done = retiring.filter { now - $0.value.watcher.lastActivity >= quietPeriod || now - $0.value.start >= maxDrain }
            if !done.isEmpty {
                TerminalEngine.controller.tick()
                for (key, r) in done {
                    r.view.delegate = nil
                    retiring.removeValue(forKey: key)
                    r.view.controller = nil  // frees the surface
                    freed += 1
                }
                // Drain what the IO thread queued while it was joined (its child_exited above all)
                // while the old pointer is still unknown to the app. Otherwise a new surface that gets
                // the same address can be marked exited and its first key closes it
                // (Lakr233/libghostty-spm#95).
                TerminalEngine.controller.tick()
            }
            if retiring.isEmpty { break }
            try? await Task.sleep(for: tickInterval)
        }
        drain = nil
    }

    /// SIGHUP to the pty's foreground group: the `sh` wrapper and its `joiner attach`. Ghostty
    /// sends the same at free; sending it early lets the output stop while the main thread is free.
    private static func hangUp(_ pgid: pid_t?) {
        guard let pgid, pgid > 1, pgid != getpgrp(), pgid != getpid() else { return }
        killpg(pgid, SIGHUP)
    }
}
