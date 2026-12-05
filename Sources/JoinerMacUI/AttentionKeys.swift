import AppKit
import JoinerProtocol
import JoinerTerminal

/// Keyboard answers for the card over the terminal. They work while the terminal has the keyboard,
/// so they use keys a terminal doesn't need: ⌘↩ allows, ⌥⌘↩ always allows, ⌘. denies, and ⌥⌘1 to
/// ⌥⌘9 pick an option by its place. Plain 1, 2, 3 and Esc still go to the terminal, where the
/// agent's own dialog answers them. Once the card is clicked it has the keyboard (`cardFocus`):
/// plain 1 to 9 pick its options and Esc hands the keyboard back to the terminal.
enum AttentionKeys {
    enum Key: Equatable {
        case allow, allowAlways, deny
        case option(Int)
    }

    static func key(chars: String?, modifiers: NSEvent.ModifierFlags) -> Key? {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard let chars else { return nil }
        switch (mods, chars) {
        case (.command, "\r"): return .allow
        case ([.command, .option], "\r"): return .allowAlways
        case (.command, "."): return .deny
        case ([.command, .option], _):
            guard let n = Int(chars), (1...9).contains(n) else { return nil }
            return .option(n - 1)
        default: return nil
        }
    }

    /// A plain 1 to 9, for a card that has the keyboard.
    static func plainDigit(chars: String?, modifiers: NSEvent.ModifierFlags) -> Key? {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard mods.isEmpty, let chars, let n = Int(chars), (1...9).contains(n) else { return nil }
        return .option(n - 1)
    }

    /// The option `key` picks on `a`, if any.
    static func option(_ key: Key, in a: Attention) -> AttentionOption? {
        switch key {
        case .allow: a.allowOption
        case .allowAlways: a.kind == .permission ? a.options.first { $0.role == .allowAlways } : nil
        case .deny: a.denyOption
        case .option(let i): a.options.indices.contains(i) ? a.options[i] : nil
        }
    }

    /// The key shown on an option's button.
    static func hint(for o: AttentionOption, in a: Attention, focused: Bool = false) -> String? {
        if a.kind == .permission {
            if o.id == a.allowOption?.id { return "⌘↩" }
            if o.role == .allowAlways { return "⌥⌘↩" }
            if o.id == a.denyOption?.id { return "⌘." }
        }
        guard let i = a.options.firstIndex(where: { $0.id == o.id }), i < 9 else { return nil }
        return focused ? "\(i + 1)" : "⌥⌘\(i + 1)"
    }
}

extension AppModel {
    /// Answers the card on screen from the keyboard (`AttentionKeys`). Installed once with the model.
    func installAttentionKeys() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Typing in the terminal answers a prompt only the terminal can show: its card, which
            // covers the bottom of the terminal, steps aside.
            MainActor.assumeIsolated {
                guard let self, let window = event.window, TerminalFocus.isTerminal(window.firstResponder),
                      let s = self.paletteCurrentSession, let a = self.attention(for: s.id), a.isTerminalOnly else { return }
                self.dismiss(a)
            }
            // A card that was clicked has the keyboard until a terminal or a text field takes it.
            let plain = MainActor.assumeIsolated { () -> Bool? in
                guard let self, let focus = self.cardFocus else { return nil }
                let responder = event.window?.firstResponder
                guard let window = event.window, !(window is NSPanel), window.attachedSheet == nil,
                      !TerminalFocus.isTerminal(responder), !(responder is NSText),
                      let s = self.paletteCurrentSession, let a = self.attention(for: s.id), a.id == focus else {
                    self.cardFocus = nil
                    return nil
                }
                if event.keyCode == 53 {   // Esc
                    self.cardFocus = nil
                    TerminalPool.shared.requestFocus()
                    return true
                }
                guard let key = AttentionKeys.plainDigit(chars: event.charactersIgnoringModifiers, modifiers: event.modifierFlags),
                      let o = AttentionKeys.option(key, in: a), self.canSend else { return false }
                self.answer(a, option: o)
                return true
            }
            if plain == true { return nil }
            guard let key = AttentionKeys.key(chars: event.charactersIgnoringModifiers, modifiers: event.modifierFlags)
            else { return event }
            let took = MainActor.assumeIsolated { () -> Bool in
                // Only in the main window with nothing over it: a sheet's ⌘↩ is its own.
                guard let window = event.window, !(window is NSPanel), window.sheetParent == nil, window.attachedSheet == nil,
                      let self, let s = self.paletteCurrentSession, (self.pages[s.projectID] ?? .agents) == .agents,
                      let a = self.attention(for: s.id),
                      let o = AttentionKeys.option(key, in: a), self.canSend else { return false }
                self.answer(a, option: o)
                return true
            }
            return took ? nil : event
        }
    }
}
