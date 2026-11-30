import Foundation

/// Tells keystrokes apart from what a terminal sends on its own: focus in and out (mode 1004, which
/// Claude Code turns on), mouse reports, and answers to queries (device attributes, mode and cursor
/// reports, OSC colors, XTVERSION). Only keystrokes mean a person is typing into the agent.
///
/// Found live: the Mac message box hands the keyboard back to the terminal right after a send, the
/// terminal reports focus-in (`ESC [ I`), and that report counted as typing, so the message's Enter
/// was dropped as if the person had started editing.
enum TerminalReports {
    /// True when `data` holds anything a person typed. A sequence cut off at the end counts as typing.
    static func containsTyping(_ data: Data) -> Bool {
        let b = [UInt8](data)
        var i = 0
        while i < b.count {
            guard b[i] == 0x1B, i + 1 < b.count, let end = reportEnd(b, from: i) else { return true }
            i = end
        }
        return false
    }

    /// Where the report starting at `start` (an ESC) ends, or nil when it isn't a report.
    private static func reportEnd(_ b: [UInt8], from start: Int) -> Int? {
        switch b[start + 1] {
        case UInt8(ascii: "["): return csiReportEnd(b, from: start + 2)
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"): return stringEnd(b, from: start + 2)
        default: return nil
        }
    }

    /// OSC, DCS and APC replies: up to BEL or ST (`ESC \`).
    private static func stringEnd(_ b: [UInt8], from start: Int) -> Int? {
        var i = start
        while i < b.count {
            if b[i] == 0x07 { return i + 1 }
            if b[i] == 0x1B { return i + 1 < b.count && b[i + 1] == UInt8(ascii: "\\") ? i + 2 : nil }
            i += 1
        }
        return nil
    }

    private static func csiReportEnd(_ b: [UInt8], from start: Int) -> Int? {
        var i = start
        while i < b.count, (0x30...0x3F).contains(b[i]) { i += 1 }
        let params = Array(b[start..<i])
        let intermediatesStart = i
        while i < b.count, (0x20...0x2F).contains(b[i]) { i += 1 }
        let intermediates = Array(b[intermediatesStart..<i])
        guard i < b.count, (0x40...0x7E).contains(b[i]) else { return nil }
        let final = b[i]
        let end = i + 1
        let lead = params.first
        switch final {
        case UInt8(ascii: "I"), UInt8(ascii: "O"):
            // Focus in and out. With parameters these are keys in some encodings.
            return params.isEmpty && intermediates.isEmpty ? end : nil
        case UInt8(ascii: "M") where params.isEmpty && intermediates.isEmpty:
            // X10 mouse: three bytes follow.
            return end + 3 <= b.count ? end + 3 : nil
        case UInt8(ascii: "M"), UInt8(ascii: "m"):
            return lead == UInt8(ascii: "<") ? end : nil                       // SGR mouse
        case UInt8(ascii: "c"):
            return lead == UInt8(ascii: "?") || lead == UInt8(ascii: ">") || lead == UInt8(ascii: "=") ? end : nil  // DA
        case UInt8(ascii: "y"):
            return intermediates == [UInt8(ascii: "$")] ? end : nil              // DECRPM
        case UInt8(ascii: "u"):
            return lead == UInt8(ascii: "?") ? end : nil                       // kitty keyboard flags
        case UInt8(ascii: "n"), UInt8(ascii: "t"):
            return end                                                         // DSR, window reports
        case UInt8(ascii: "R"):
            // Cursor position. `CSI 1 ; m R` is also a modified F3, so row 1 counts as a key.
            let row = params.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false).first ?? []
            return lead == UInt8(ascii: "?") || (!row.isEmpty && row != [UInt8(ascii: "1")]) ? end : nil
        default:
            return nil
        }
    }
}
