import AppKit
import CoreGraphics
import Foundation

/// A key combination such as `cmd+shift+s`, `return` or `ctrl+alt+f5`.
public struct CUKeyCombo: Sendable, Equatable {
    public var keyCode: CGKeyCode
    public var flags: CGEventFlags

    public static func == (a: CUKeyCombo, b: CUKeyCombo) -> Bool { a.keyCode == b.keyCode && a.flags.rawValue == b.flags.rawValue }

    /// Virtual key codes on an ANSI keyboard (HIToolbox `kVK_*`). Letters and digits are by position, so
    /// shortcuts work the same whatever the input source.
    static let codes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
        "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111,
    ]

    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "meta": .maskCommand, "super": .maskCommand,
        "shift": .maskShift, "alt": .maskAlternate, "option": .maskAlternate, "opt": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl, "fn": .maskSecondaryFn,
    ]

    /// Parses `cmd+s`, `Cmd-Shift-Z`, `escape`. Nil with the reason when a part is unknown.
    public static func parse(_ text: String) -> Result<CUKeyCombo, CUError> {
        let raw = text.trimmingCharacters(in: .whitespaces).lowercased()
        // "+" itself as the key: "cmd++".
        var parts = raw.split(separator: "+", omittingEmptySubsequences: true).map(String.init)
        if raw.hasSuffix("++") { parts.append("=") }
        if parts.count == 1, raw.contains("-"), raw.count > 1, codes[raw] == nil {
            parts = raw.split(separator: "-").map(String.init)
        }
        guard let key = parts.last else { return .failure(CUError("No key given.")) }
        var flags: CGEventFlags = []
        for m in parts.dropLast() {
            guard let f = modifiers[m] else { return .failure(CUError("Unknown modifier '\(m)'. Use cmd, shift, alt, ctrl or fn.")) }
            flags.insert(f)
        }
        guard let code = codes[key] else {
            return .failure(CUError("Unknown key '\(key)'. Use a letter, digit, return, tab, space, escape, delete, arrows (left, right, up, down), home, end, pageup, pagedown or f1 to f12."))
        }
        return .success(CUKeyCombo(keyCode: code, flags: flags))
    }
}

/// An error an agent can act on.
public struct CUError: Error, Sendable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Input delivered to one process only, never to the system's event stream, so the owner's cursor doesn't
/// move and the app in front stays in front. Mouse events carry the target window's number in the public
/// "window under mouse pointer" fields so the app routes them to that window even when it's behind others.
/// (Background delivery to a pid is the approach Cua Driver documents, MIT, cua.ai/docs; we use only the
/// public `CGEvent.postToPid`, not its SkyLight calls.)
enum CUEvents {
    /// A private event source: its button and modifier state is separate from the owner's keyboard and mouse.
    static func source() -> CGEventSource? { CGEventSource(stateID: .privateState) }

    static func click(pid: pid_t, at p: CGPoint, windowID: CGWindowID?, right: Bool, count: Int) {
        let src = source()
        let (down, up): (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        let button: CGMouseButton = right ? .right : .left
        for n in 1...max(1, min(count, 3)) {
            for type in [down, up] {
                guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { continue }
                e.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                if let w = windowID { target(e, window: w) }
                e.postToPid(pid)
            }
        }
    }

    static func target(_ e: CGEvent, window: CGWindowID) {
        e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
        e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
    }

    static func key(pid: pid_t, _ combo: CUKeyCombo) {
        let src = source()
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: combo.keyCode, keyDown: down) else { continue }
            e.flags = combo.flags
            e.postToPid(pid)
        }
    }

    /// Types text as Unicode key events, 16 UTF-16 units per event (the documented maximum is 20).
    static func type(pid: pid_t, _ text: String) {
        let src = source()
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            i += 16
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                chunk.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                e.postToPid(pid)
            }
        }
    }

    /// Pixel scroll at a point (positive dy scrolls content down, as a trackpad swipe up does).
    static func scroll(pid: pid_t, at p: CGPoint, windowID: CGWindowID?, dx: Int32, dy: Int32) {
        guard let e = CGEvent(scrollWheelEvent2Source: source(), units: .pixel, wheelCount: 2, wheel1: -dy, wheel2: -dx, wheel3: 0) else { return }
        e.location = p
        if let w = windowID { target(e, window: w) }
        e.postToPid(pid)
    }

    /// The owner's opt-in fallback: brings the app forward, clicks through the system event stream, then
    /// puts the cursor and the previous front app back. Used only for a click the background path can't do.
    @MainActor
    static func foregroundClick(pid: pid_t, at p: CGPoint, right: Bool, count: Int) async {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        let previous = NSWorkspace.shared.frontmostApplication
        let cursor = CGEvent(source: nil)?.location
        app.activate()
        try? await Task.sleep(for: .milliseconds(200))   // activation lands asynchronously
        let src = CGEventSource(stateID: .hidSystemState)
        let (down, up): (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        for n in 1...max(1, min(count, 3)) {
            for type in [down, up] {
                guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: right ? .right : .left) else { continue }
                e.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                e.post(tap: .cghidEventTap)
            }
        }
        try? await Task.sleep(for: .milliseconds(100))
        if let cursor { CGWarpMouseCursorPosition(cursor) }
        if let previous, previous.processIdentifier != app.processIdentifier { previous.activate() }
    }
}
