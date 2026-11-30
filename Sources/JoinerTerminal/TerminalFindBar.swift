import AppKit

/// The find bar over a terminal's top-right corner: a field, the match count and previous/next.
/// Return and ⌘G go to the next match, Shift-Return and ⇧⌘G to the previous one, Esc closes it.
/// Ghostty does the searching and the highlighting; this only sends the needle and shows the count.
final class TerminalFindBar: NSView, NSSearchFieldDelegate {
    var onChange: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onClose: (() -> Void)?

    let field = NSSearchField()
    private let count = NSTextField(labelWithString: "")
    private let glass = NSGlassEffectView()
    private lazy var previous = button("chevron.up", "Previous match (⇧⌘G)", #selector(goPrevious))
    private lazy var next = button("chevron.down", "Next match (⌘G)", #selector(goNext))
    private lazy var done = button("xmark", "Close (Esc)", #selector(close))

    static let size = NSSize(width: 360, height: 36)

    override init(frame: NSRect) {
        super.init(frame: frame)
        field.placeholderString = "Find"
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = self
        // Typing reports through the delegate; the field's own clear button only through its action.
        field.target = self
        field.action = #selector(fieldChanged)
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.setAccessibilityLabel("Find in terminal")
        count.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.alignment = .right
        count.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [field, count, previous, next, done])
        row.orientation = .horizontal
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 6)
        row.setCustomSpacing(10, after: count)
        row.setCustomSpacing(2, after: previous)
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true

        glass.cornerRadius = Self.size.height / 2
        glass.contentView = row
        addSubview(glass)
        glass.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor), glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Find")
        setCount(total: nil, selected: nil, needle: "")
    }

    required init?(coder: NSCoder) { nil }

    private func button(_ symbol: String, _ help: String, _ action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: help) ?? NSImage()
        let b = NSButton(image: image, target: self, action: action)
        b.bezelStyle = .accessoryBarAction
        b.isBordered = false
        b.toolTip = help
        b.setAccessibilityLabel(help)
        b.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        b.contentTintColor = .secondaryLabelColor
        b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        return b
    }

    /// "3 of 12", "No matches", or nothing while the needle is empty or the count isn't known yet.
    nonisolated static func countText(total: Int?, selected: Int?, needle: String) -> String {
        guard !needle.isEmpty, let total else { return "" }
        if total == 0 { return "No matches" }
        guard let selected, selected >= 0, selected < total else { return total == 1 ? "1 match" : "\(total) matches" }
        return "\(selected + 1) of \(total)"
    }

    func setCount(total: Int?, selected: Int?, needle: String) {
        count.stringValue = Self.countText(total: total, selected: selected, needle: needle)
        let none = total == 0 && !needle.isEmpty
        count.textColor = none ? .systemRed : .secondaryLabelColor
        previous.isEnabled = (total ?? 0) > 0
        next.isEnabled = (total ?? 0) > 0
    }

    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    @objc private func fieldChanged() { onChange?(field.stringValue) }
    @objc private func goNext() { onNext?() }
    @objc private func goPrevious() { onPrevious?() }
    @objc private func close() { onClose?() }

    func controlTextDidChange(_ obj: Notification) {
        onChange?(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { onPrevious?() } else { onNext?() }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard window?.firstResponder === field.currentEditor(), event.charactersIgnoringModifiers?.lowercased() == "g" else {
            return super.performKeyEquivalent(with: event)
        }
        if mods == [.command] { onNext?(); return true }
        if mods == [.command, .shift] { onPrevious?(); return true }
        return super.performKeyEquivalent(with: event)
    }
}
