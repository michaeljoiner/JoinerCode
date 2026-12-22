import AppKit
import GhosttyTerminal
import JoinerProtocol

/// One surface plus what's drawn over it: the scroll strip, and on demand the find bar, link
/// hints and a picture preview. Moves between host views as one piece, so a kept terminal comes
/// back with its overlays and markers.
final class TerminalStackView: NSView {
    let surfaceView: LinkClickView
    let strip = TerminalScrollStrip(frame: .zero)

    init(surface: LinkClickView) {
        surfaceView = surface
        super.init(frame: .zero)
        addSubview(surface)
        addSubview(strip)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        if surfaceView.frame != bounds { surfaceView.frame = bounds }
        strip.frame = NSRect(x: bounds.maxX - TerminalScrollStrip.width - 1, y: 4,
                             width: TerminalScrollStrip.width, height: max(0, bounds.height - 8))
        for case let bar as TerminalFindBar in subviews { bar.frame = TerminalStackView.findBarFrame(in: bounds) }
        for case let hints as TerminalHintOverlay in subviews { hints.frame = bounds }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    static func findBarFrame(in bounds: NSRect) -> NSRect {
        let s = TerminalFindBar.size
        let w = min(s.width, max(200, bounds.width - 24))
        return NSRect(x: bounds.maxX - w - 14, y: 10, width: w, height: s.height)
    }
}

/// The terminal's extras, per surface: search, turn markers, link hints, link menus and previews,
/// progress and notifications. Everything here runs on an event (a delegate call or a key), never
/// on a timer or per frame.
@MainActor
final class SurfaceChrome {
    let stack: TerminalStackView
    var view: LinkClickView { stack.surfaceView }
    let sessionID: SessionID
    var linkDirectory: String?
    var resolveLink: LinkResolving?
    var openInApp: (@MainActor (URL) -> Void)?
    /// Shows a line about a link where its address shows on hover; nil takes it away.
    var onLinkNote: (@MainActor (String?) -> Void)?
    /// Where the pointer last let go, from the top left.
    var lastClick: CGPoint?
    private var following: Task<Void, Never>?
    /// A view shows this surface (set by the host).
    var isShown = false

    private(set) var surface: TerminalSurface?
    private(set) var scrollbar: TerminalScrollbar?
    private(set) var markers = TurnMarkers()

    private(set) var findBar: TerminalFindBar?
    private var needle = ""
    private var hints: TerminalHintOverlay?
    private var preview: TerminalLinkPreview?
    private var previewTask: Task<Void, Never>?
    private var previewing: String?

    init(view: LinkClickView, sessionID: SessionID) {
        stack = TerminalStackView(surface: view)
        self.sessionID = sessionID
        view.chrome = self
        TerminalActivity.shared.register(self)
    }

    // MARK: Surface lifecycle

    func attach(_ s: TerminalSurface) {
        surface = s
        LiveSurfaces.add(s)
    }

    func detach() {
        if let surface { LiveSurfaces.remove(surface) }
        surface = nil
        TerminalActivity.shared.setProgress(nil, for: sessionID)
    }

    /// The surface is being freed: drop what points at it.
    func retire() {
        detach()
        previewTask?.cancel()
        following?.cancel()
        dismissHints(refocus: false)
    }

    private var scale: CGFloat { stack.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func refocusTerminal() {
        guard isShown, let w = view.window else { return }
        w.makeFirstResponder(view)
    }

    // MARK: Search

    /// ⌘F: Ghostty starts a search (seeded with the selection) and calls back to show the bar.
    func startSearch() {
        if surface?.performBindingAction("start_search") != true { showFindBar(needle: nil) }
    }

    func didStartSearch(needle seed: String?) { showFindBar(needle: seed) }

    func didEndSearch() { hideFindBar() }

    func didUpdateSearch(total: Int?) {
        searchTotal = total
        findBar?.setCount(total: searchTotal, selected: searchSelected, needle: needle)
    }

    func didUpdateSearch(selected: Int?) {
        searchSelected = selected
        findBar?.setCount(total: searchTotal, selected: searchSelected, needle: needle)
    }

    private var searchTotal: Int?
    private var searchSelected: Int?

    var isSearching: Bool { findBar != nil }

    private func showFindBar(needle seed: String?) {
        let bar = findBar ?? makeFindBar()
        if let seed, !seed.isEmpty, seed != bar.field.stringValue {
            bar.field.stringValue = seed
            search(seed)
        }
        bar.focus()
    }

    private func makeFindBar() -> TerminalFindBar {
        let bar = TerminalFindBar(frame: TerminalStackView.findBarFrame(in: stack.bounds))
        bar.onChange = { [weak self] in self?.search($0) }
        bar.onNext = { [weak self] in self?.navigate(next: true) }
        bar.onPrevious = { [weak self] in self?.navigate(next: false) }
        bar.onClose = { [weak self] in self?.closeSearch() }
        stack.addSubview(bar)
        findBar = bar
        return bar
    }

    func search(_ text: String) {
        guard text != needle else { return }
        needle = text
        searchTotal = nil; searchSelected = nil
        findBar?.setCount(total: nil, selected: nil, needle: text)
        surface?.performBindingAction("search:\(text)")
    }

    func navigate(next: Bool) {
        guard !needle.isEmpty else { return }
        surface?.performBindingAction(next ? "navigate_search:next" : "navigate_search:previous")
    }

    func closeSearch() {
        if surface?.performBindingAction("end_search") != true { hideFindBar() }
    }

    private func hideFindBar() {
        guard let bar = findBar else { return }
        let hadFocus = bar.window?.firstResponder === bar.field.currentEditor()
        bar.removeFromSuperview()
        findBar = nil
        needle = ""; searchTotal = nil; searchSelected = nil
        if hadFocus { refocusTerminal() }
    }

    // MARK: Scroll and turn markers

    func didUpdateScrollbar(_ s: TerminalScrollbar) {
        let shrank = scrollbar.map { s.total < $0.total } ?? false
        scrollbar = s
        if shrank { markers.clamp(total: s.total) }
        stack.strip.update(markers: markers, total: s.total, offset: s.offset, visible: s.len)
    }

    /// A turn started now: marks the cursor's row (the prompt just sent).
    func markTurn() {
        guard let s = scrollbar, s.total > 0 else { return }
        let atBottom = s.offset + s.len >= s.total
        let cursor = atBottom ? surface?.cursorViewportRow(scale: scale).map(UInt64.init) : nil
        let row = s.total - s.len + (cursor ?? s.len - 1)
        markers.add(min(row, s.total - 1))
        stack.strip.update(markers: markers, total: s.total, offset: s.offset, visible: s.len)
    }

    /// ⌘↑ / ⌘↓. False when there's no turn that way, so Ghostty's own binding can run.
    func jumpTurn(next: Bool) -> Bool {
        guard let s = scrollbar, let surface, !markers.rows.isEmpty else { return false }
        if next {
            if let t = markers.next(after: s.offset), t + s.len < s.total {
                return surface.scrollToRow(UInt(t))
            }
            return surface.performBindingAction("scroll_to_bottom")
        }
        guard let t = markers.previous(before: s.offset) else { return false }
        return surface.scrollToRow(UInt(t))
    }

    // MARK: Link hints

    /// ⇧⌘E: labels every link and path in view.
    func showHints() {
        guard hints == nil, let surface, let viewport = surface.viewportText(scale: scale) else { TerminalSound.beep(); return }
        let found = TerminalHints.scan(viewport.rows)
        guard !found.isEmpty else { TerminalSound.beep(); return }
        let overlay = TerminalHintOverlay(frame: stack.bounds, hints: found, viewport: viewport, accent: .controlAccentColor)
        overlay.onPick = { [weak self] in self?.open($0) }
        overlay.onDismiss = { [weak self] in self?.dismissHints(refocus: true) }
        if let findBar { stack.addSubview(overlay, positioned: .below, relativeTo: findBar) } else { stack.addSubview(overlay) }
        hints = overlay
        stack.window?.makeFirstResponder(overlay)
    }

    var isShowingHints: Bool { hints != nil }

    func dismissHints(refocus: Bool) {
        guard let overlay = hints else { return }
        hints = nil
        overlay.onDismiss = nil
        overlay.removeFromSuperview()
        if refocus { refocusTerminal() }
    }

    private func open(_ hint: TerminalHint) {
        let viewport = surface?.viewportText(scale: scale)
        dismissHints(refocus: true)
        let tap = viewport.flatMap { LinkFollowing.tap(rows: $0.rows, row: hint.row, column: hint.column) }
        follow(tap, reported: hint.text, word: hint.kind == .path ? hint.text : nil, inApp: false)
    }

    // MARK: Following links

    /// Opens what is at `point` (from the view's top left). `reported` is the link Ghostty found there, `word`
    /// the word it sees; both only count when the daemon can't say.
    func follow(at point: CGPoint, reported: String?, word: String?, inApp: Bool) {
        follow(tap(at: point, reported: reported), reported: reported, word: word, inApp: inApp)
    }

    private func follow(_ tap: LinkTap?, reported: String?, word: String?, inApp: Bool) {
        following?.cancel()
        following = Task { [weak self] in
            guard let found = await self?.target(tap, reported: reported, word: word), !Task.isCancelled, let self else { return }
            switch found {
            case .open(let t):
                if inApp || TerminalLinkActions.isSaved(t.url), let openInApp = self.openInApp, TerminalLinkActions.isPage(t.url) { openInApp(t.url) } else if !LinkOpener.perform(t) { TerminalSound.beep() }
            case .gone(let path): self.note("Not there any more: \(path)"); TerminalSound.beep()
            case .nothing: if reported != nil { TerminalSound.beep() }
            }
        }
    }

    /// ⌘ with the right button: the link's menu, once it's known what the link is.
    func showLinkMenu(at point: CGPoint, reported: String?, word: String?) {
        let tap = tap(at: point, reported: reported)
        following?.cancel()
        following = Task { [weak self] in
            guard let found = await self?.target(tap, reported: reported, word: word), !Task.isCancelled, let self else { return }
            switch found {
            case .open(let t):
                TerminalLinkActions.menu(for: t, openInApp: self.openInApp)
                    .popUp(positioning: nil, at: NSPoint(x: point.x, y: self.view.bounds.height - point.y), in: self.view)
            case .gone(let path): self.note("Not there any more: \(path)")
            case .nothing: break
            }
        }
    }

    private enum Found { case open(LinkOpener.Target), gone(String), nothing }

    private func target(_ tap: LinkTap?, reported: String?, word: String?) async -> Found {
        if let resolveLink, let tap {
            switch await resolveLink(tap) {
            case .target(let t):
                if t.kind == .missing { return .gone(t.path ?? "") }
                if let opens = LinkFollowing.opens(t) { return .open(opens) }
            case .nothing: if reported == nil { return .nothing }
            case .unavailable: break
            }
        }
        let base = linkDirectory
        return await Task.detached(priority: .userInitiated) {
            if let reported, let t = LinkOpener.resolve(reported, base: base) { return Found.open(t) }
            if let word, let t = LinkOpener.resolveLoose(word, base: base) { return Found.open(t) }
            return .nothing
        }.value
    }

    private func tap(at point: CGPoint, reported: String?) -> LinkTap? {
        guard let viewport = surface?.viewportText(scale: scale), viewport.cellSize.width > 0, viewport.cellSize.height > 0 else { return nil }
        let row = Int(((point.y - viewport.origin.y) / viewport.cellSize.height).rounded(.down))
        let column = Int(((point.x - viewport.origin.x) / viewport.cellSize.width).rounded(.down))
        guard var tap = LinkFollowing.tap(rows: viewport.rows, row: row, column: column) else { return nil }
        // An address that isn't written on screen came with the text (OSC 8), so it is the answer.
        if let reported, !LinkFollowing.isVisible(reported, in: tap.rows) { tap.address = reported }
        return tap
    }

    private func note(_ text: String) {
        onLinkNote?(text)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.view.hoverLink == nil else { return }
            self.onLinkNote?(nil)
        }
    }

    // MARK: Link menu and preview

    /// Right-click on a link or a path that exists: Open, Reveal in Finder, Copy. Only what the terminal can tell
    /// at once; `showLinkMenu` asks the daemon.
    func linkMenu(at point: CGPoint) -> NSMenu? {
        guard let surface, !surface.hasSelection(), !surface.isMouseCaptured else { return nil }
        surface.sendMousePos(x: point.x, y: point.y)
        let raw = view.hoverLink ?? view.wordUnderPointer()
        guard let raw, !raw.isEmpty else { return nil }
        let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?)]}>…").union(.whitespaces))
        guard let target = LinkOpener.resolve(word, base: linkDirectory) else { return nil }
        return TerminalLinkActions.menu(for: target, openInApp: openInApp)
    }

    /// ⌘ over a link: a picture or PDF path gets a Quick Look preview by the pointer.
    func hoverChanged(_ link: String?) {
        guard link != previewing else { return }
        previewing = link
        previewTask?.cancel()
        previewTask = nil
        preview?.removeFromSuperview()
        preview = nil
        guard let link else { return }
        let base = linkDirectory
        let scale = scale
        previewTask = Task { [weak self] in
            let image: NSImage? = await Task.detached(priority: .userInitiated) {
                guard let t = LinkOpener.resolve(link, base: base), TerminalLinkActions.isPreviewable(t.url) else { return nil }
                return await TerminalLinkActions.thumbnail(t.url, size: CGSize(width: 240, height: 240), scale: scale)
            }.value
            guard let self, !Task.isCancelled, self.previewing == link, let image else { return }
            self.showPreview(image, name: (link as NSString).lastPathComponent)
        }
    }

    private func showPreview(_ image: NSImage, name: String) {
        let card = TerminalLinkPreview(frame: .zero)
        let size = card.show(image, name: name)
        var at = stack.convert(stack.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        at.x += 14; at.y += 18
        if at.x + size.width > stack.bounds.maxX - 8 { at.x = stack.bounds.maxX - size.width - 8 }
        if at.y + size.height > stack.bounds.maxY - 8 { at.y -= size.height + 30 }
        card.frame = NSRect(origin: NSPoint(x: max(8, at.x), y: max(8, at.y)), size: size)
        stack.addSubview(card)
        preview = card
    }

    // MARK: Progress and focus

    func didReportProgress(_ state: TerminalProgressState, percent: Int?) {
        TerminalActivity.shared.setProgress(TerminalProgress(state, percent: percent), for: sessionID)
    }

    /// On screen in the key window (the app being frontmost is checked by the caller).
    var isInFocus: Bool {
        guard isShown, let w = stack.window else { return false }
        return w.isKeyWindow && w.occlusionState.contains(.visible)
    }
}
