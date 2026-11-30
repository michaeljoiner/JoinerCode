import AppKit

/// The terminal's own key equivalents.
enum TerminalShortcut: Equatable {
    case find, findNext, findPrevious, previousTurn, nextTurn, hints

    init?(_ event: NSEvent) {
        self.init(key: event.charactersIgnoringModifiers, keyCode: event.keyCode, modifiers: event.modifierFlags)
    }

    init?(key: String?, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        let mods = modifiers.intersection([.command, .shift, .option, .control])
        let k = key?.lowercased()
        switch (mods, k, keyCode) {
        case ([.command], "f", _): self = .find
        case ([.command], "g", _): self = .findNext
        case ([.command, .shift], "g", _): self = .findPrevious
        case ([.command, .shift], "e", _): self = .hints
        case ([.command], _, 126): self = .previousTurn
        case ([.command], _, 125): self = .nextTurn
        default: return nil
        }
    }
}
