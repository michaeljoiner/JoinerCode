import AppKit
import JoinerProtocol
import JoinerTerminal

/// Keyboard answers for the card over the terminal. They work while the terminal has the keyboard,
/// so they use keys a terminal doesn't need: ⌘↩ allows, ⌥⌘↩ always allows, ⌘. denies, and ⌥⌘1 to
/// ⌥⌘9 pick an option by its place. Plain 1, 2, 3 and Esc still go to the terminal, where the
/// agent's own dialog answers them. The keys of a card that has the focus are `NeedCardKeys`.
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

    /// The option `key` picks on `a`, if any.
    static func option(_ key: Key, in a: Attention) -> AttentionOption? {
        // Something that can't be undone takes a click.
        if a.request?.destructive == true, key == .allow || key == .allowAlways { return nil }
        return switch key {
        case .allow: a.allowOption
        case .allowAlways: a.kind == .permission ? a.options.first { $0.role == .allowAlways } : nil
        case .deny: a.denyOption
        case .option(let i): a.options.indices.contains(i) ? a.options[i] : nil
        }
    }

    /// The key shown on an option's button.
    static func hint(for o: AttentionOption, in a: Attention) -> String? {
        if a.kind == .permission {
            if o.id == a.allowOption?.id { return "⌘↩" }
            if o.role == .allowAlways { return "⌥⌘↩" }
            if o.id == a.denyOption?.id { return "⌘." }
        }
        guard let i = a.options.firstIndex(where: { $0.id == o.id }), i < 9 else { return nil }
        return "⌥⌘\(i + 1)"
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
