import AppKit

/// Keeps typing in the agent's terminal. A click on a card, a panel, selectable text or empty space
/// can leave the keyboard with something that ignores keys (the window itself, a read-only text view,
/// SwiftUI's host view), and what is typed next goes nowhere: the message the person thought they
/// sent never reached the agent. When a key that types arrives while nothing that takes typing has
/// the keyboard, the visible terminal gets the keyboard first and then the key.
///
/// Text fields, web views, device screens and other views that take keys keep them. Shortcuts (⌘ or
/// ⌃) and Esc are never moved: Esc in the terminal would interrupt the agent.
@MainActor
public enum TerminalKeyboard {
    /// The terminal that had the keyboard last; preferred when several are on screen (split view).
    weak static var lastFocused: LinkClickView?

    /// What has the keyboard, as far as typing goes.
    public enum Holder: Equatable, Sendable {
        /// Nothing that takes typing: the window, SwiftUI's host view, or no responder.
        case nothing
        /// Text that can be selected but not edited.
        case readOnlyText
        /// A text field or editor.
        case editableText
        /// A terminal.
        case terminal
        /// Anything else that took the keyboard on purpose (a web view, a device screen, hint mode).
        case other
    }

    public static func holder(of responder: NSResponder?) -> Holder {
        switch responder {
        case nil, is NSWindow: return .nothing
        case is LinkClickView: return .terminal
        case let text as NSTextView: return text.isEditable ? .editableText : .readOnlyText
        case let field as NSTextField: return field.isEditable ? .editableText : .readOnlyText
        case let view as NSView where isSwiftUIHost(view): return .nothing
        default: return .other
        }
    }

    /// SwiftUI's hosting view holds the keyboard when a SwiftUI control (not a text field) was clicked.
    static func isSwiftUIHost(_ view: NSView) -> Bool {
        var type: AnyClass? = Swift.type(of: view)
        while let t = type {
            if NSStringFromClass(t).contains("HostingView") { return true }
            type = class_getSuperclass(t)
        }
        return false
    }

    /// Whether a key pressed while `holder` has the keyboard belongs in the terminal instead.
    public nonisolated static func movesToTerminal(holder: Holder, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard holder == .nothing || holder == .readOnlyText else { return false }
        guard modifiers.intersection([.command, .control]).isEmpty else { return false }
        return keyCode != escapeKeyCode
    }

    nonisolated static let escapeKeyCode: UInt16 = 53

    /// The terminal typing goes to in `window`: the last one with the keyboard while it is still on
    /// screen there, else the first one on screen.
    public static func target(in window: NSWindow) -> NSView? {
        if let last = lastFocused, isOnScreen(last, in: window) { return last }
        guard let root = window.contentView else { return nil }
        return firstTerminal(in: root, window: window)
    }

    private static func isOnScreen(_ view: LinkClickView, in window: NSWindow) -> Bool {
        view.window === window && !view.isHiddenOrHasHiddenAncestor && view.chrome?.isShown != false
    }

    private static func firstTerminal(in view: NSView, window: NSWindow) -> NSView? {
        if let t = view as? LinkClickView, isOnScreen(t, in: window) { return t }
        for sub in view.subviews {
            if let t = firstTerminal(in: sub, window: window) { return t }
        }
        return nil
    }

    /// Gives the terminal the keyboard when `event` is typing that would otherwise go nowhere. The
    /// event itself is left alone: AppKit delivers it to the new first responder. True when it moved.
    @discardableResult
    public static func redirect(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type == .keyDown, !(window is NSPanel), window.attachedSheet == nil,
              movesToTerminal(holder: holder(of: window.firstResponder), keyCode: event.keyCode, modifiers: event.modifierFlags),
              let terminal = target(in: window) else { return false }
        return window.makeFirstResponder(terminal)
    }

    /// Watches key presses for the app's lifetime. `when` says whether the terminal on screen is what
    /// the person is working in (no palette, launcher or other overlay of the app's own is open).
    public static func install(when allowed: @escaping @MainActor (NSWindow) -> Bool) {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                if let window = event.window, allowed(window) { redirect(event, in: window) }
            }
            return event
        }
    }
}
