import AppKit
import GhosttyKit
import GhosttyTerminal

/// The Ghostty view, where ⌘-click follows a link whatever the program on screen is doing.
///
/// Ghostty alone falls short in three ways. A program that takes the mouse (Claude Code and Codex full
/// screen) takes ⌘-clicks with it, so here ⌘ with the mouse always belongs to the terminal. Its matcher
/// misses a dotless folder or a lone file name, and cuts an address at the row where the program wrapped it.
/// And some links never show their address at all. So every ⌘-click goes to `SurfaceChrome.follow`, which
/// asks the daemon what is there, with what Ghostty found as the fallback. ⌘ with ⇧ opens a page in JoinerCode.
final class LinkClickView: GhosttyTerminal.TerminalView {
    /// The link Ghostty reports under the pointer, kept by the coordinator.
    var hoverLink: String?
    /// Search, hints, turn jumps and link menus for this surface.
    weak var chrome: SurfaceChrome?

    /// The terminal's own shortcuts, taken before Ghostty sees them: ⌘F find, ⌘G and ⇧⌘G next and
    /// previous match, ⌘↑ and ⌘↓ previous and next turn, ⇧⌘E link hints.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self, let chrome,
              let shortcut = TerminalShortcut(event) else { return super.performKeyEquivalent(with: event) }
        switch shortcut {
        case .find: chrome.startSearch()
        case .findNext, .findPrevious:
            guard chrome.isSearching else { return super.performKeyEquivalent(with: event) }
            chrome.navigate(next: shortcut == .findNext)
        case .previousTurn, .nextTurn:
            guard chrome.jumpTurn(next: shortcut == .nextTurn) else { return super.performKeyEquivalent(with: event) }
        case .hints: chrome.showHints()
        }
        return true
    }

    /// Remembered as the terminal typing goes back to (`TerminalKeyboard`).
    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { TerminalKeyboard.lastFocused = self }
        return took
    }

    /// Right-click on a link or path offers Open, Reveal in Finder and Copy; elsewhere it does what
    /// it always did (Copy for a selection, otherwise the click goes to the program).
    override func rightMouseDown(with event: NSEvent) {
        let p = point(event)
        // With ⌘ held it's always about the link, even when the program has the mouse.
        if Self.follows(event.modifierFlags), let chrome {
            window?.makeFirstResponder(self)
            linkMenuShown = true
            chrome.showLinkMenu(at: p, reported: hoverLink, word: wordUnderPointer())
            return
        }
        if let menu = chrome?.linkMenu(at: p) {
            window?.makeFirstResponder(self)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    private var linkMenuShown = false

    override func rightMouseUp(with event: NSEvent) {
        if linkMenuShown { linkMenuShown = false; return }
        super.rightMouseUp(with: event)
    }

    /// Where a ⌘-click that the program must not see began.
    private var linkPress: CGPoint?
    private var isShowingLinks = false

    /// ⌘ alone or with ⇧: the ones that follow links.
    private static func follows(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.contains(.command) && flags.isDisjoint(with: [.control, .option])
    }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    /// Ghostty looks for links while a program has the mouse only when ⇧ is held too, so it is told so.
    private func hoverLinks(at p: CGPoint) {
        chrome?.surface?.sendMousePos(x: p.x, y: p.y, modifiers: [.super_, .shift])
        isShowingLinks = true
    }

    override func mouseMoved(with event: NSEvent) {
        if Self.follows(event.modifierFlags), chrome?.surface?.isMouseCaptured == true { hoverLinks(at: point(event)); return }
        isShowingLinks = false
        super.mouseMoved(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        guard let window, let surface = chrome?.surface, surface.isMouseCaptured else { return }
        let held = Self.follows(event.modifierFlags)
        guard held || isShowingLinks else { return }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(p) else { return }
        // Off the view and back: Ghostty doesn't look again at a spot it has already checked.
        surface.sendMousePos(x: -1, y: -1)
        if held { hoverLinks(at: CGPoint(x: p.x, y: bounds.height - p.y)) }
        else { isShowingLinks = false; surface.sendMousePos(x: p.x, y: bounds.height - p.y) }
    }

    override func mouseDown(with event: NSEvent) {
        linkPress = nil
        guard Self.follows(event.modifierFlags), let surface = chrome?.surface,
              surface.isMouseCaptured || event.modifierFlags.contains(.shift) else { super.mouseDown(with: event); return }
        window?.makeFirstResponder(self)
        linkPress = point(event)
    }

    override func mouseDragged(with event: NSEvent) {
        if linkPress == nil { super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        let p = point(event)
        let here = event.modifierFlags.contains(.shift)
        if let start = linkPress {
            linkPress = nil
            if hypot(p.x - start.x, p.y - start.y) < 5 { chrome?.follow(at: p, reported: hoverLink, word: wordUnderPointer(), inApp: here) }
            return
        }
        let plain = Self.follows(event.modifierFlags) && event.clickCount == 1 && hoverLink == nil
        // Ghostty opens a link it found itself, through `terminalDidRequestOpenURL`.
        chrome?.lastClick = p
        super.mouseUp(with: event)
        if plain { chrome?.follow(at: p, reported: nil, word: wordUnderPointer(), inApp: false) }
    }

    /// Ghostty's word at the last mouse position (`selection-word-chars` boundaries, so `/` stays
    /// in and `:` splits).
    func wordUnderPointer() -> String? {
        guard let s = rawSurface else { return nil }
        var out = ghostty_text_s()
        guard ghostty_surface_quicklook_word(s, &out) else { return nil }
        defer { ghostty_surface_free_text(s, &out) }
        guard let ptr = out.text, out.text_len > 0 else { return nil }
        let bytes = UnsafeBufferPointer(start: ptr, count: Int(out.text_len)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The libghostty surface. The wrapper keeps it private (`core.surface.surface`) and has no
    /// public word lookup, so it's read by reflection. Nil if that layout ever changes, and the
    /// fallback just does nothing.
    var rawSurface: ghostty_surface_t? {
        guard let core = Self.child("core", of: self),
              let wrapper = Self.child("surface", of: core),
              let raw = Self.child("surface", of: wrapper) else { return nil }
        return raw as? ghostty_surface_t
    }

    /// True while the wrapper still has the private fields `rawSurface` walks to (`core`, then
    /// `core.surface`). Checked on a fresh view with no surface, so it needs no window or GPU;
    /// the last hop (`TerminalSurface.surface`) only exists on a live surface and is covered by
    /// the live smoke test. A libghostty-spm update that renames these turns this false.
    static let privateLayoutIntact: Bool = {
        let probe = LinkClickView(frame: .zero)
        guard let core = child("core", of: probe) else { return false }
        return hasField("surface", in: core)
    }()

    private static func hasField(_ name: String, in value: Any) -> Bool {
        var mirror: Mirror? = Mirror(reflecting: value)
        while let m = mirror {
            if m.children.contains(where: { $0.label == name }) { return true }
            mirror = m.superclassMirror
        }
        return false
    }

    /// A stored property by name, searching superclasses and unwrapping optionals.
    private static func child(_ name: String, of value: Any) -> Any? {
        var mirror: Mirror? = Mirror(reflecting: value)
        while let m = mirror {
            if let c = m.children.first(where: { $0.label == name }) { return unwrap(c.value) }
            mirror = m.superclassMirror
        }
        return nil
    }

    private static func unwrap(_ value: Any) -> Any? {
        let m = Mirror(reflecting: value)
        guard m.displayStyle == .optional else { return value }
        return m.children.first.map { unwrap($0.value) } ?? nil
    }
}
