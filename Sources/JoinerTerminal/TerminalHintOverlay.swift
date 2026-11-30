import AppKit
import GhosttyTerminal

/// Hint mode: a letter badge on every link and path in view. Typing a label opens that one; Esc or
/// any other key leaves. Drawn once when it opens and again only as letters narrow the choice.
final class TerminalHintOverlay: NSView {
    var onPick: ((TerminalHint) -> Void)?
    var onDismiss: (() -> Void)?

    private(set) var hints: [TerminalHint]
    private let viewport: TerminalViewportText
    private var typed = ""
    private let accent: NSColor

    init(frame: NSRect, hints: [TerminalHint], viewport: TerminalViewportText, accent: NSColor) {
        self.hints = hints
        self.viewport = viewport
        self.accent = accent
        super.init(frame: frame)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Link hints: type a letter to open, Esc to cancel")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var visibleHints: [TerminalHint] { TerminalHints.matching(hints, typed: typed) }

    override func draw(_ dirtyRect: NSRect) {
        let font = NSFont.monospacedSystemFont(ofSize: max(10, min(13, viewport.cellSize.height * 0.62)), weight: .bold)
        let ink = NSColor(white: 0.04, alpha: 1)
        for hint in visibleHints {
            let target = viewport.rect(column: hint.column, row: hint.row, length: hint.length)
            // The match itself: a soft underline in the accent color.
            accent.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: NSRect(x: target.minX, y: target.maxY - 2, width: target.width, height: 2),
                         xRadius: 1, yRadius: 1).fill()
            // The badge, over the first cells.
            let remaining = String(hint.label.dropFirst(typed.count)).uppercased()
            let text = NSAttributedString(string: remaining, attributes: [.font: font, .foregroundColor: ink])
            let size = text.size()
            let badge = NSRect(x: target.minX - 1, y: target.minY + (target.height - size.height - 2) / 2,
                               width: size.width + 8, height: size.height + 2)
            NSColor.black.withAlphaComponent(0.35).setFill()
            NSBezierPath(roundedRect: badge.offsetBy(dx: 0, dy: 1), xRadius: 4, yRadius: 4).fill()
            NSColor(red: 1, green: 0.84, blue: 0.35, alpha: 1).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 4, yRadius: 4).fill()
            text.draw(at: NSPoint(x: badge.minX + 4, y: badge.minY + 1))
        }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased(), ch.count == 1,
              TerminalHints.alphabet.contains(ch) else {
            onDismiss?()
            return
        }
        typed += ch
        let left = visibleHints
        if left.count == 1, left[0].label == typed {
            onPick?(left[0])
        } else if left.isEmpty {
            TerminalSound.beep()
            onDismiss?()
        } else {
            needsDisplay = true
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return false }
        onDismiss?()
        return false
    }

    override func mouseDown(with event: NSEvent) { onDismiss?() }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { Task { @MainActor [weak self] in self?.onDismiss?() } }
        return ok
    }
}
