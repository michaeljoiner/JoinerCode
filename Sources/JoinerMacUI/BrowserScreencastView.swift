import SwiftUI
import AppKit

/// Draws the latest screencast frame, letterboxed, and (while the user has taken over) turns clicks,
/// drags, hover, scrolling, keys and modifier keys into input events for the daemon. Positions are sent
/// as fractions of the frame; the daemon converts them to CSS pixels with the page's real viewport size.
/// Hover and drag moves are throttled to about 30 a second, and the view only tracks the pointer while
/// the user has taken over.
struct BrowserScreencastView: NSViewRepresentable {
    var frame: CGImage?
    var takeOver: Bool
    var onInput: (JSONDict) -> Void

    func makeNSView(context: Context) -> FrameNSView {
        let v = FrameNSView()
        v.onInput = onInput
        return v
    }

    func updateNSView(_ v: FrameNSView, context: Context) {
        v.onInput = onInput
        v.takeOver = takeOver
        v.setFrame(frame)
    }
}

final class FrameNSView: NSView {
    var onInput: ((JSONDict) -> Void)?
    var takeOver = false {
        didSet {
            guard takeOver != oldValue else { return }
            window?.invalidateCursorRects(for: self)
            updateTrackingAreas()
            if takeOver {
                window?.makeFirstResponder(self)
            } else {
                moveWork?.cancel(); moveWork = nil; pendingMove = nil
                scrollWork?.cancel(); scrollWork = nil; pendingScroll = .zero; scrollAnchor = nil
            }
        }
    }
    private var imageSize: CGSize = .zero
    private var pendingScroll = CGPoint.zero
    private var scrollAnchor: CGPoint?
    private var scrollWork: DispatchWorkItem?
    private var pendingMove: JSONDict?
    private var moveWork: DispatchWorkItem?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { takeOver }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.magnificationFilter = .linear
        layer?.minificationFilter = .trilinear
    }

    required init?(coder: NSCoder) { nil }

    func setFrame(_ image: CGImage?) {
        if let image { imageSize = CGSize(width: image.width, height: image.height) }
        layer?.contents = image
    }

    override func resetCursorRects() {
        if takeOver { addCursorRect(bounds, cursor: .pointingHand) }
    }

    // MARK: Mouse

    private func fraction(_ e: NSEvent) -> CGPoint? {
        BrowserFrameMapping.fraction(of: convert(e.locationInWindow, from: nil), imageSize: imageSize, viewSize: bounds.size)
    }

    private func mouse(_ type: String, _ e: NSEvent, button: String = "left") {
        guard takeOver, let f = fraction(e) else { return }
        flushMove()   // the pointer gets where the click happens first
        onInput?(["kind": "mouse", "type": type, "nx": f.x, "ny": f.y, "button": button, "clickCount": max(1, e.clickCount),
                  "modifiers": Self.modifiers(e)])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking); self.tracking = nil }
        // Hover events only while the user drives; otherwise the view costs nothing on pointer moves.
        guard takeOver else { return }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseDown(with e: NSEvent) {
        guard takeOver else { super.mouseDown(with: e); return }
        window?.makeFirstResponder(self)
        mouse("down", e)
    }
    override func mouseUp(with e: NSEvent) { takeOver ? mouse("up", e) : super.mouseUp(with: e) }

    override func rightMouseDown(with e: NSEvent) {
        guard takeOver else { super.rightMouseDown(with: e); return }
        window?.makeFirstResponder(self)
        mouse("down", e, button: "right")
    }
    override func rightMouseUp(with e: NSEvent) { takeOver ? mouse("up", e, button: "right") : super.rightMouseUp(with: e) }
    override func otherMouseDown(with e: NSEvent) { takeOver ? mouse("down", e, button: "middle") : super.otherMouseDown(with: e) }
    override func otherMouseUp(with e: NSEvent) { takeOver ? mouse("up", e, button: "middle") : super.otherMouseUp(with: e) }

    // Hover (no button) and drags (button held) become throttled moves.
    override func mouseMoved(with e: NSEvent) { takeOver ? queueMove(e, button: "none") : super.mouseMoved(with: e) }
    override func mouseDragged(with e: NSEvent) { takeOver ? queueMove(e, button: "left") : super.mouseDragged(with: e) }
    override func rightMouseDragged(with e: NSEvent) { takeOver ? queueMove(e, button: "right") : super.rightMouseDragged(with: e) }
    override func otherMouseDragged(with e: NSEvent) { takeOver ? queueMove(e, button: "middle") : super.otherMouseDragged(with: e) }

    private func queueMove(_ e: NSEvent, button: String) {
        guard let f = fraction(e) else { return }
        pendingMove = ["kind": "mouse", "type": "move", "nx": f.x, "ny": f.y, "button": button, "clickCount": 0,
                       "modifiers": Self.modifiers(e)]
        guard moveWork == nil else { return }
        // About 30 moves a second; the timer exists only while the pointer moves.
        let w = DispatchWorkItem { [weak self] in self?.flushMove() }
        moveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.033, execute: w)
    }

    private func flushMove() {
        moveWork?.cancel(); moveWork = nil
        guard let m = pendingMove else { return }
        pendingMove = nil
        onInput?(m)
    }

    override func scrollWheel(with e: NSEvent) {
        guard takeOver, let f = fraction(e) else { super.scrollWheel(with: e); return }
        // Natural scrolling: content follows the fingers, so the page's wheel delta is the opposite sign.
        // A mouse wheel reports lines, not pixels; the page expects pixels.
        let perLine: CGFloat = e.hasPreciseScrollingDeltas ? 1 : Self.pixelsPerLine
        pendingScroll.x -= e.scrollingDeltaX * perLine
        pendingScroll.y -= e.scrollingDeltaY * perLine
        scrollAnchor = f
        guard scrollWork == nil else { return }
        // Coalesce to about 30 events a second; the timer exists only while scrolling.
        let w = DispatchWorkItem { [weak self] in self?.flushScroll() }
        scrollWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.033, execute: w)
    }

    /// Pixels per line for a mouse wheel notch, about what browsers scroll per line.
    static let pixelsPerLine: CGFloat = 16

    private func flushScroll() {
        scrollWork = nil
        guard takeOver, let f = scrollAnchor, pendingScroll != .zero else { return }
        onInput?(["kind": "mouse", "type": "wheel", "nx": f.x, "ny": f.y, "deltaX": pendingScroll.x, "deltaY": pendingScroll.y])
        pendingScroll = .zero
    }

    // MARK: Keys

    /// macOS key code to (CDP key, code, Windows virtual key code, text) for keys that are not plain text.
    private static let special: [UInt16: (key: String, code: String, vk: Int, text: String?)] = [
        36: ("Enter", "Enter", 13, "\r"), 76: ("Enter", "NumpadEnter", 13, "\r"), 51: ("Backspace", "Backspace", 8, nil),
        48: ("Tab", "Tab", 9, nil), 53: ("Escape", "Escape", 27, nil), 117: ("Delete", "Delete", 46, nil),
        123: ("ArrowLeft", "ArrowLeft", 37, nil), 126: ("ArrowUp", "ArrowUp", 38, nil),
        124: ("ArrowRight", "ArrowRight", 39, nil), 125: ("ArrowDown", "ArrowDown", 40, nil),
        115: ("Home", "Home", 36, nil), 119: ("End", "End", 35, nil), 116: ("PageUp", "PageUp", 33, nil), 121: ("PageDown", "PageDown", 34, nil),
    ]

    static func modifiers(_ e: NSEvent) -> Int {
        var m = 0
        let f = e.modifierFlags
        if f.contains(.option) { m |= 1 }
        if f.contains(.control) { m |= 2 }
        if f.contains(.command) { m |= 4 }
        if f.contains(.shift) { m |= 8 }
        return m
    }

    /// Modifier keys by macOS key code: (CDP key, code, Windows virtual key code, flag).
    private static let modifierKeys: [UInt16: (key: String, code: String, vk: Int, flag: NSEvent.ModifierFlags)] = [
        56: ("Shift", "ShiftLeft", 16, .shift), 60: ("Shift", "ShiftRight", 16, .shift),
        59: ("Control", "ControlLeft", 17, .control), 62: ("Control", "ControlRight", 17, .control),
        58: ("Alt", "AltLeft", 18, .option), 61: ("Alt", "AltRight", 18, .option),
        55: ("Meta", "MetaLeft", 91, .command), 54: ("Meta", "MetaRight", 93, .command),
    ]

    /// Shift, Control, Option and Command presses on their own, so pages see modifier keydown/keyup
    /// (shortcuts, shift-select, modifier-aware drags).
    override func flagsChanged(with e: NSEvent) {
        guard takeOver, let m = Self.modifierKeys[e.keyCode] else { super.flagsChanged(with: e); return }
        let down = e.modifierFlags.contains(m.flag)
        onInput?(["kind": "key", "type": down ? "down" : "up", "key": m.key, "code": m.code, "keyCode": m.vk,
                  "modifiers": Self.modifiers(e)])
    }

    /// Key and code for a shortcut key such as Control+A or Command+K: the unmodified character.
    static func shortcut(_ e: NSEvent) -> (key: String, code: String, vk: Int)? {
        guard let c = e.charactersIgnoringModifiers?.lowercased(), c.count == 1, let u = c.unicodeScalars.first else { return nil }
        if ("a"..."z").contains(c) { return (c, "Key" + c.uppercased(), Int(u.value) - 32) }
        if ("0"..."9").contains(c) { return (c, "Digit" + c, Int(u.value)) }
        return u.value >= 32 && u.value < 127 ? (c, "", 0) : nil
    }

    override func keyDown(with e: NSEvent) {
        guard takeOver else { super.keyDown(with: e); return }
        let flags = e.modifierFlags
        if flags.contains(.command), e.charactersIgnoringModifiers == "v", let s = NSPasteboard.general.string(forType: .string) {
            onInput?(["kind": "text", "text": s])
            return
        }
        // Command and Control shortcuts go to the page as keys with modifiers, without text. Menu
        // shortcuts (Command-W, Command-Q) never get here: the menu bar handles them first.
        if (flags.contains(.command) || flags.contains(.control)), Self.special[e.keyCode] == nil, let k = Self.shortcut(e) {
            onInput?(["kind": "key", "type": "down", "key": k.key, "code": k.code, "keyCode": k.vk, "modifiers": Self.modifiers(e)])
            return
        }
        if let s = Self.special[e.keyCode] {
            var ev: JSONDict = ["kind": "key", "type": "down", "key": s.key, "code": s.code, "keyCode": s.vk, "modifiers": Self.modifiers(e)]
            if let t = s.text { ev["text"] = t }
            onInput?(ev)
            return
        }
        guard let chars = e.characters, !chars.isEmpty, chars.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else { return }
        let upper = chars.uppercased().unicodeScalars.first?.value ?? 0
        onInput?(["kind": "key", "type": "down", "key": chars, "code": "", "keyCode": Int(upper < 128 ? upper : 0), "text": chars,
                  "modifiers": Self.modifiers(e) & ~8])
    }

    override func keyUp(with e: NSEvent) {
        guard takeOver else { super.keyUp(with: e); return }
        let flags = e.modifierFlags
        if (flags.contains(.command) || flags.contains(.control)), Self.special[e.keyCode] == nil, let k = Self.shortcut(e) {
            if !(flags.contains(.command) && k.key == "v") {
                onInput?(["kind": "key", "type": "up", "key": k.key, "code": k.code, "keyCode": k.vk, "modifiers": Self.modifiers(e)])
            }
            return
        }
        if let s = Self.special[e.keyCode] {
            onInput?(["kind": "key", "type": "up", "key": s.key, "code": s.code, "keyCode": s.vk, "modifiers": Self.modifiers(e)])
        } else if let chars = e.characters, !chars.isEmpty, !e.modifierFlags.contains(.command) {
            let upper = chars.uppercased().unicodeScalars.first?.value ?? 0
            onInput?(["kind": "key", "type": "up", "key": chars, "code": "", "keyCode": Int(upper < 128 ? upper : 0)])
        }
    }
}
