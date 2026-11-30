import Foundation

/// A parsed key or chord such as `Enter`, `a`, `Meta+a`, `Shift+Tab`.
public struct KeyChord: Sendable, Equatable {
    public var key: String
    public var code: String
    public var keyCode: Int
    public var modifiers: Int      // Alt 1, Ctrl 2, Meta 4, Shift 8
    public var text: String?
    public var commands: [String]

    public static func parse(_ input: String) -> KeyChord? {
        var parts = input.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        if input.hasSuffix("++") { parts = Array(parts.dropLast(2)) + ["+"] }
        guard let rawKey = parts.last, !rawKey.isEmpty else { return nil }
        var mods = 0
        for m in parts.dropLast() {
            switch m.lowercased() {
            case "alt", "option": mods |= 1
            case "ctrl", "control": mods |= 2
            case "meta", "cmd", "command": mods |= 4
            case "shift": mods |= 8
            default: return nil
            }
        }
        let named: [String: (String, String, Int, String?)] = [
            "enter": ("Enter", "Enter", 13, "\r"), "return": ("Enter", "Enter", 13, "\r"),
            "tab": ("Tab", "Tab", 9, nil), "escape": ("Escape", "Escape", 27, nil), "esc": ("Escape", "Escape", 27, nil),
            "backspace": ("Backspace", "Backspace", 8, nil), "delete": ("Delete", "Delete", 46, nil),
            "arrowup": ("ArrowUp", "ArrowUp", 38, nil), "arrowdown": ("ArrowDown", "ArrowDown", 40, nil),
            "arrowleft": ("ArrowLeft", "ArrowLeft", 37, nil), "arrowright": ("ArrowRight", "ArrowRight", 39, nil),
            "home": ("Home", "Home", 36, nil), "end": ("End", "End", 35, nil),
            "pageup": ("PageUp", "PageUp", 33, nil), "pagedown": ("PageDown", "PageDown", 34, nil),
            "space": (" ", "Space", 32, " "), " ": (" ", "Space", 32, " "),
        ]
        if let n = named[rawKey.lowercased()] {
            return KeyChord(key: n.0, code: n.1, keyCode: n.2, modifiers: mods, text: mods & 6 == 0 ? n.3 : nil, commands: [])
        }
        guard rawKey.count == 1, let scalar = rawKey.unicodeScalars.first else { return nil }
        let ch = rawKey
        let upper = ch.uppercased()
        var code = ""
        var vk = Int(upper.unicodeScalars.first?.value ?? 0)
        if scalar.properties.isAlphabetic, scalar.isASCII { code = "Key\(upper)" }
        else if scalar.isASCII, ("0"..."9").contains(ch) { code = "Digit\(ch)" }
        else { vk = Int(scalar.value) }
        var commands: [String] = []
        if mods & 6 != 0 && mods & 9 == 0 {
            switch ch.lowercased() {
            case "a": commands = ["selectAll"]
            case "c": commands = ["copy"]
            case "v": commands = ["paste"]
            case "x": commands = ["cut"]
            case "z": commands = ["undo"]
            default: break
            }
        }
        let shifted = mods & 8 != 0 ? upper : ch
        return KeyChord(key: shifted, code: code, keyCode: vk, modifiers: mods,
                        text: mods & 6 == 0 ? shifted : nil, commands: commands)
    }
}
