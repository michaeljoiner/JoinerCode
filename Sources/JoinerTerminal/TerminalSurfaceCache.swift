import AppKit
import GhosttyTerminal

/// Keeps terminal surfaces alive while no view shows them, so a terminal that leaves the screen
/// (another agent picked, another project opened) comes back as it was instead of
/// being rebuilt from a replay. A surface that stays unshown for `hiddenLifetime`, or that is the
/// oldest past `maxHidden` unshown ones, is freed. One deadline task runs only while something
/// unshown is waiting to be freed.
@MainActor
public final class TerminalSurfaceCache {
    public let hiddenLifetime: Duration
    public let maxHidden: Int

    @MainActor
    final class Entry {
        let key: String
        let chrome: SurfaceChrome
        let coordinator: TerminalView.Coordinator
        let createdAt = ContinuousClock.now
        weak var host: TerminalHostView?
        /// When the surface was last taken off screen; nil while a view shows it.
        var hiddenSince: ContinuousClock.Instant?

        init(key: String, chrome: SurfaceChrome, coordinator: TerminalView.Coordinator) {
            self.key = key; self.chrome = chrome; self.coordinator = coordinator
        }

        /// The Ghostty view.
        var view: LinkClickView { chrome.view }
        /// The Ghostty view with its overlays: what a host shows.
        var stack: TerminalStackView { chrome.stack }

        /// Frees the surface (after the drain in `SurfaceRetirement`).
        func retire() {
            coordinator.clearCallbacks()
            chrome.retire()
            SurfaceRetirement.retire(view)
        }
    }

    private var entries: [String: Entry] = [:]
    private var reaper: Task<Void, Never>?
    private var reaperDeadline: ContinuousClock.Instant?

    public init(hiddenLifetime: Duration = .seconds(120), maxHidden: Int = 6) {
        self.hiddenLifetime = hiddenLifetime
        self.maxHidden = max(0, maxHidden)
    }

    /// Surfaces kept, shown or not.
    public var count: Int { entries.count }
    /// Surfaces kept that no view shows.
    public var hiddenCount: Int { entries.values.count(where: { $0.hiddenSince != nil }) }
    public func contains(_ key: String) -> Bool { entries[key] != nil }
    /// How long ago the surface under `key` was created.
    public func age(of key: String) -> Duration? { entries[key].map { .now - $0.createdAt } }

    /// Whether a surface under `key` is still worth keeping once nobody shows it (false for an ended or
    /// removed session's run). Nil keeps everything until it expires.
    public var isWanted: (@MainActor (String) -> Bool)?

    /// Frees the unshown surfaces `isWanted` turned down. Call when what it answers changed.
    public func releaseUnwanted() {
        guard let isWanted else { return }
        for e in Array(entries.values) where e.hiddenSince != nil && !isWanted(e.key) { discard(e.key) }
    }

    /// Frees the surface under `key`, taking it off screen if a view still shows it.
    public func discard(_ key: String) {
        guard let e = entries.removeValue(forKey: key) else { return }
        if let host = e.host { host.forget(e) }
        e.retire()
        schedule()
    }

    func entry(_ key: String) -> Entry? { entries[key] }

    /// Pastes `text` into the surface kept under `key`, as a paste (bracketed, never keys). False when
    /// there is no surface yet.
    @discardableResult
    public func paste(_ text: String, key: String) -> Bool {
        entries[key]?.view.paste(text: text) ?? false
    }

    func insert(_ e: Entry) {
        if let old = entries[e.key], old !== e { discard(old.key) }
        entries[e.key] = e
    }

    func didShow(_ e: Entry) {
        guard entries[e.key] === e else { return }
        e.hiddenSince = nil
        schedule()
    }

    func didHide(_ e: Entry) {
        guard entries[e.key] === e else { return }
        if let isWanted, !isWanted(e.key) { discard(e.key); return }
        e.hiddenSince = .now
        reap()
    }

    /// Unshown keys to free now: those hidden for `lifetime` or longer, then the oldest of the rest
    /// beyond `cap`.
    nonisolated public static func expired(hidden: [(key: String, since: ContinuousClock.Instant)], now: ContinuousClock.Instant,
                               lifetime: Duration, cap: Int) -> [String] {
        let oldestFirst = hidden.sorted { $0.since < $1.since }
        let stale = oldestFirst.filter { now - $0.since >= lifetime }
        let fresh = oldestFirst.filter { now - $0.since < lifetime }
        return stale.map(\.key) + fresh.prefix(max(0, fresh.count - cap)).map(\.key)
    }

    /// A run's key: the run itself, then "<run>#<generation>" for each surface rebuilt after its
    /// attach process ended.
    nonisolated public static func key(run: String, generation: Int) -> String {
        generation == 0 ? run : "\(run)#\(generation)"
    }

    /// True when `key` belongs to one of `runs` (any generation).
    nonisolated public static func key(_ key: String, isIn runs: Set<String>) -> Bool {
        if runs.contains(key) { return true }
        guard let hash = key.lastIndex(of: "#") else { return false }
        return runs.contains(String(key[..<hash]))
    }

    /// How long to wait before rebuilding a surface whose attach process ended while its session still
    /// runs: 0.5 s, doubling per failure in a row, at most 8 s.
    nonisolated public static func retryDelay(attempt: Int) -> Duration {
        .milliseconds(500 * (1 << min(max(0, attempt), 4)))
    }

    private func reap() {
        let hidden = entries.values.compactMap { e in e.hiddenSince.map { (key: e.key, since: $0) } }
        for key in Self.expired(hidden: hidden, now: .now, lifetime: hiddenLifetime, cap: maxHidden) {
            discard(key)
        }
        schedule()
    }

    /// Arms one task for the earliest hidden surface's deadline, or none when nothing is hidden.
    private func schedule() {
        let next = entries.values.compactMap(\.hiddenSince).min().map { $0 + hiddenLifetime }
        guard next != reaperDeadline else { return }
        reaper?.cancel()
        reaper = nil
        reaperDeadline = next
        guard let next else { return }
        reaper = Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            self.reaperDeadline = nil
            self.reaper = nil
            self.reap()
        }
    }
}

/// What `TerminalView` puts in the hierarchy: a plain container that shows one surface. The surface
/// is a subview, so it can move to another container (or none) without being rebuilt.
final class TerminalHostView: NSView {
    private(set) var entry: TerminalSurfaceCache.Entry?
    /// Where the surface goes back when this view lets go of it; nil frees it instead.
    weak var cache: TerminalSurfaceCache?
    private(set) var visible = true
    private var lastFocusRequest: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    func show(_ e: TerminalSurfaceCache.Entry, visible: Bool) {
        if entry === e { setVisible(visible); return }
        detach()
        if let other = e.host, other !== self { other.forget(e) }   // the newest view showing it wins
        entry = e
        e.host = self
        self.visible = visible
        addSubview(e.stack)
        fit()
        e.view.setSurfaceVisible(visible)
        e.chrome.isShown = visible
        cache?.didShow(e)
    }

    /// Lets go of the surface: back to the cache, or freed when there is none.
    func detach() {
        guard let e = entry else { return }
        forget(e)
        e.view.setSurfaceVisible(false)
        e.chrome.isShown = false
        if let cache, cache.entry(e.key) === e {
            e.coordinator.onHoverLink = nil
            e.coordinator.onTitleChange = nil
            cache.didHide(e)
        } else {
            e.retire()
        }
    }

    /// Drops the surface without freeing it (another view or the cache owns it now).
    func forget(_ e: TerminalSurfaceCache.Entry) {
        guard entry === e else { return }
        entry = nil
        if e.host === self { e.host = nil }
        if e.stack.superview === self { e.stack.removeFromSuperview() }
    }

    /// Pauses rendering while hidden, and gives up the keyboard so keys can't reach a terminal
    /// nobody is looking at. Does nothing when visibility didn't change.
    func setVisible(_ v: Bool) {
        guard v != visible, let e = entry else { return }
        visible = v
        e.view.setSurfaceVisible(v)
        e.chrome.isShown = v
        if !v, let w = e.stack.window, let r = w.firstResponder as? NSView, r.isDescendant(of: e.stack) {
            w.makeFirstResponder(nil)
        }
        if v { fit() }
    }

    /// Moves keyboard focus to the surface when `token` is new. A view seeing its first token only
    /// takes focus when no text field has it.
    func requestFocus(_ token: Int?) {
        guard let token, token != lastFocusRequest else { return }
        let first = lastFocusRequest == nil
        lastFocusRequest = token
        Task { @MainActor [weak self] in
            guard let self, self.visible, let t = self.entry?.view, self.entry?.stack.superview === self else { return }
            // Not in a window yet (a view made in this pass): `viewDidMoveToWindow` finishes the job.
            guard let w = t.window else { self.pendingFocus = first ? .ifFree : .always; return }
            if first, w.firstResponder is NSText { return }
            t.acquireProgrammaticFocus()
        }
    }

    private enum PendingFocus { case always, ifFree }
    private var pendingFocus: PendingFocus?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let pending = pendingFocus, let w = window else { return }
        pendingFocus = nil
        guard visible, let t = entry?.view, entry?.stack.superview === self else { return }
        if pending == .ifFree, w.firstResponder is NSText { return }
        t.acquireProgrammaticFocus()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fit()
    }

    override func layout() {
        super.layout()
        fit()
    }

    /// The surface follows this view's size while visible. Hidden, it keeps the size it had, so a
    /// window or panel drag doesn't resize (and redraw) agents nobody is watching.
    private func fit() {
        guard let t = entry?.stack, t.superview === self, bounds.width > 0, bounds.height > 0 else { return }
        if !visible, t.frame.width > 0, t.frame.height > 0 {
            if t.frame.origin != .zero { t.setFrameOrigin(.zero) }
            return
        }
        if t.frame != bounds { t.frame = bounds }
    }
}
