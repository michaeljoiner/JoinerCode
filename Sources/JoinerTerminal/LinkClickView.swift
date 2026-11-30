import AppKit
import GhosttyKit
import GhosttyTerminal

/// The Ghostty view with a fallback for ⌘-clicks Ghostty doesn't see as links. Its link matcher
/// only takes a bare relative path when it has a dot in it, so `marketing/youtube/duo/` or a lone
/// `thumb_a.jpg` never light up. When ⌘-click lands on no link, the word under the pointer is
/// tried as a path instead.
final class LinkClickView: GhosttyTerminal.TerminalView {
    /// The link Ghostty reports under the pointer, kept by the coordinator.
    var hoverLink: String?
    /// Called with the word under a ⌘-click that hit no link.
    var onPlainWordCommandClick: ((String) -> Void)?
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
        let p = convert(event.locationInWindow, from: nil)
        if let menu = chrome?.linkMenu(at: CGPoint(x: p.x, y: bounds.height - p.y)) {
            window?.makeFirstResponder(self)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let commandClick = event.modifierFlags.contains(.command) && event.clickCount == 1 && hoverLink == nil
        super.mouseUp(with: event)
        guard commandClick, let word = wordUnderPointer(), !word.isEmpty else { return }
        onPlainWordCommandClick?(word)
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
