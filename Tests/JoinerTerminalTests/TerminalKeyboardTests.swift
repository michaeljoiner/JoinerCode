import AppKit
import Testing
@testable import JoinerTerminal

/// Typing lands in the visible terminal when a click left the keyboard with something that ignores
/// keys, and nowhere else changes hands.
@MainActor
@Suite struct TerminalKeyboardTests {
    @Test func whatHoldsTheKeyboard() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        #expect(TerminalKeyboard.holder(of: nil) == .nothing)
        #expect(TerminalKeyboard.holder(of: window) == .nothing)
        let label = NSTextView(); label.isEditable = false
        #expect(TerminalKeyboard.holder(of: label) == .readOnlyText)
        #expect(TerminalKeyboard.holder(of: NSTextView()) == .editableText)
        #expect(TerminalKeyboard.holder(of: NSTextField(string: "x")) == .editableText)
        #expect(TerminalKeyboard.holder(of: NSTextField(labelWithString: "x")) == .readOnlyText)
        #expect(TerminalKeyboard.holder(of: LinkClickView(frame: .zero)) == .terminal)
        #expect(TerminalKeyboard.holder(of: NSView()) == .other)
    }

    @Test func onlyTypingMoves() {
        let plain: NSEvent.ModifierFlags = []
        // Return, a letter, an arrow and Shift-typed text move from nowhere or read-only text.
        for code: UInt16 in [36, 0, 126] {
            #expect(TerminalKeyboard.movesToTerminal(holder: .nothing, keyCode: code, modifiers: plain))
            #expect(TerminalKeyboard.movesToTerminal(holder: .readOnlyText, keyCode: code, modifiers: .shift))
        }
        // Esc would interrupt the agent; shortcuts belong to the menu or the view.
        #expect(!TerminalKeyboard.movesToTerminal(holder: .nothing, keyCode: 53, modifiers: plain))
        #expect(!TerminalKeyboard.movesToTerminal(holder: .readOnlyText, keyCode: 8, modifiers: .command))
        #expect(!TerminalKeyboard.movesToTerminal(holder: .nothing, keyCode: 8, modifiers: .control))
        // A field, a terminal or a view that took the keys on purpose keeps them.
        for holder: TerminalKeyboard.Holder in [.editableText, .terminal, .other] {
            #expect(!TerminalKeyboard.movesToTerminal(holder: holder, keyCode: 36, modifiers: plain))
        }
    }

    @Test func returnAfterClickingSelectableTextReachesTheTerminal() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = root
        let terminal = LinkClickView(frame: NSRect(x: 0, y: 100, width: 400, height: 200))
        let label = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        label.isEditable = false
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 50))
        root.addSubview(terminal)
        root.addSubview(label)
        root.addSubview(field)
        #expect(TerminalKeyboard.target(in: window) === terminal)

        // Clicked selectable text: Return goes to the terminal.
        window.makeFirstResponder(label)
        #expect(TerminalKeyboard.redirect(try Self.key(36, in: window), in: window))
        #expect(window.firstResponder === terminal)

        // Nothing has the keyboard (a card that had it went away): same.
        window.makeFirstResponder(nil)
        #expect(TerminalKeyboard.redirect(try Self.key(0, chars: "a", in: window), in: window))
        #expect(window.firstResponder === terminal)

        // A text field keeps its keys, and Esc never moves.
        window.makeFirstResponder(field)
        #expect(!TerminalKeyboard.redirect(try Self.key(36, in: window), in: window))
        #expect(window.firstResponder === field)
        window.makeFirstResponder(nil)
        #expect(!TerminalKeyboard.redirect(try Self.key(53, chars: "\u{1b}", in: window), in: window))

        // A hidden terminal (another agent, kept in the pool) is never the target.
        terminal.isHidden = true
        #expect(TerminalKeyboard.target(in: window) == nil)
        #expect(!TerminalKeyboard.redirect(try Self.key(36, in: window), in: window))
    }

    static func key(_ code: UInt16, chars: String = "\r", in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: chars,
                                      charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
    }
}
