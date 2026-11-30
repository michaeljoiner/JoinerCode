import AppKit
import JoinerTerminal

extension AppModel {
    /// Typing that would go nowhere lands in the visible agent's terminal (`TerminalKeyboard`), unless
    /// one of the app's own overlays with a text field is open over it.
    func installKeyboardHome() {
        TerminalKeyboard.install { [weak self] _ in self?.terminalTakesStrayTyping ?? false }
    }

    /// Nothing of the app's own sits over the terminal and wants the keys.
    var terminalTakesStrayTyping: Bool {
        !showPalette && !showLauncher && sideChatSession == nil && renamingSession == nil
            && AgentImageCenter.shared.viewer == nil
    }
}
