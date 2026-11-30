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
        dismissHints(refocus: true)
        if hint.kind == .url {
            if !LinkOpener.open(hint.text, base: linkDirectory) { TerminalSound.beep() }
            return
        }
        let base = linkDirectory
        let text = hint.text
        Task.detached(priority: .userInitiated) {
            let target = LinkOpener.resolveLoose(text, base: base)
            await MainActor.run {
                if let target { _ = LinkOpener.perform(target) } else { TerminalSound.beep() }
            }
        }
    }

    // MARK: Link menu and preview

    /// Right-click on a link or a path that exists: Open, Reveal in Finder, Copy.
    func linkMenu(at point: CGPoint) -> NSMenu? {
        guard let surface, !surface.hasSelection(), !surface.isMouseCaptured else { return nil }
        surface.sendMousePos(x: point.x, y: point.y)
        let raw = view.hoverLink ?? view.wordUnderPointer()
        guard let raw, !raw.isEmpty else { return nil }
        let word = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?)]}>…").union(.whitespaces))
        guard let target = LinkOpener.resolve(word, base: linkDirectory) else { return nil }
        return TerminalLinkActions.menu(for: target)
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
