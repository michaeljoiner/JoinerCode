import AppKit

public enum TerminalFocus {
    /// True when `responder` is an agent terminal or sits inside one (keys typed go to the agent).
    @MainActor public static func isTerminal(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let v = view {
            if v is TerminalHostView || v is TerminalStackView { return true }
            view = v.superview
        }
        return false
    }
}
