import Foundation
import GhosttyVt

// The one file that touches libghostty-vt's C API. That API is not 1.0: one more ABI break is
// expected, so everything it needs is behind `VTScreenModel` and the `ScreenModel` protocol. The
// binary comes from Vendor/GhosttyVt (scripts/fetch-ghostty-vt.sh, pinned and signature checked).

final class VTScreenModel: ScreenModel {
    /// Callback state, kept at a stable address for the C side.
    private final class Box { var status: ProgramStatus? }

    private var terminal: GhosttyTerminal?
    private let box = Box()
    private var cols: Int, rows: Int

    /// Scrollback is the ring's job; the model only needs the visible screen.
    private static let scrollbackLines = 0

    init?(cols: Int, rows: Int) {
        self.cols = max(cols, 1); self.rows = max(rows, 1)
        var t: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &t, UInt16(clamping: self.cols), UInt16(clamping: self.rows)) == GHOSTTY_SUCCESS,
              let t else { return nil }
        terminal = t
        var lines = Self.scrollbackLines
        _ = withUnsafePointer(to: &lines) { ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, $0) }
        ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_USERDATA, Unmanaged.passUnretained(box).toOpaque())
        let onStatus: GhosttyTerminalProgramStatusFn = { _, userdata, report in
            guard let userdata, let report else { return }
            let box = Unmanaged<Box>.fromOpaque(userdata).takeUnretainedValue()
            let r = report.pointee
            guard r.id.len == 0 else { return }   // root record only
            func str(_ s: GhosttyString) -> String {
                guard let p = s.ptr, s.len > 0 else { return "" }
                return String(decoding: UnsafeBufferPointer(start: p, count: s.len), as: UTF8.self)
            }
            let state: ProgramStatus.State
            switch r.state {
            case GHOSTTY_PROGRAM_STATUS_STATE_IDLE: state = .idle
            case GHOSTTY_PROGRAM_STATUS_STATE_WORKING: state = .working
            case GHOSTTY_PROGRAM_STATUS_STATE_DONE: state = .done
            case GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED: state = .blocked
            case GHOSTTY_PROGRAM_STATUS_STATE_ERROR: state = .error
            default: state = .clear
            }
            let kind: ProgramStatus.Kind?
            switch r.kind {
            case GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION: kind = .permission
            case GHOSTTY_PROGRAM_STATUS_KIND_QUESTION: kind = .question
            case GHOSTTY_PROGRAM_STATUS_KIND_AUTH: kind = .auth
            default: kind = nil
            }
            func opt(_ s: GhosttyString) -> String? { let v = str(s); return v.isEmpty ? nil : v }
            box.status = ProgramStatus(state: state, kind: kind, app: opt(r.app), message: opt(r.message),
                                       title: opt(r.title), progress: r.progress >= 0 ? Int(r.progress) : nil)
        }
        ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, unsafeBitCast(onStatus, to: UnsafeRawPointer.self))
    }

    deinit {
        if let terminal { ghostty_terminal_free(terminal) }
    }

    /// Formats the visible screen (the active area, never scrollback). A formatter is made per call:
    /// its selection holds grid references that go stale as the terminal changes.
    private func format(emit: GhosttyFormatterFormat, full: Bool) -> Data? {
        guard let terminal else { return nil }
        var start = GhosttyGridRef(), end = GhosttyGridRef()
        start.size = MemoryLayout<GhosttyGridRef>.size; end.size = MemoryLayout<GhosttyGridRef>.size
        let a = GhosttyPoint(tag: GHOSTTY_POINT_TAG_ACTIVE, value: GhosttyPointValue(coordinate: GhosttyPointCoordinate(x: 0, y: 0)))
        let b = GhosttyPoint(tag: GHOSTTY_POINT_TAG_ACTIVE,
                             value: GhosttyPointValue(coordinate: GhosttyPointCoordinate(x: UInt16(clamping: cols - 1), y: UInt32(rows - 1))))
        guard ghostty_terminal_grid_ref(terminal, a, &start) == GHOSTTY_SUCCESS,
              ghostty_terminal_grid_ref(terminal, b, &end) == GHOSTTY_SUCCESS else { return nil }
        var sel = GhosttySelection(size: MemoryLayout<GhosttySelection>.size, start: start, end: end, rectangle: false)
        var o = GhosttyFormatterTerminalOptions()
        o.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
        o.emit = emit
        o.trim = !full
        o.unwrap = false
        o.extra.size = MemoryLayout<GhosttyFormatterTerminalExtra>.size
        o.extra.screen.size = MemoryLayout<GhosttyFormatterScreenExtra>.size
        if full {
            o.extra.modes = true
            o.extra.scrolling_region = true
            o.extra.keyboard = true
            // No palette: it is 256 OSC 4 sequences (most of the snapshot) and would override the viewer's theme.
            o.extra.pwd = true
            o.extra.screen.cursor = true
            o.extra.screen.style = true
            o.extra.screen.kitty_keyboard = true
            o.extra.screen.charsets = true
        }
        return withUnsafePointer(to: &sel) { selPtr -> Data? in
            o.selection = selPtr
            var f: GhosttyFormatter?
            guard ghostty_formatter_terminal_new(nil, &f, terminal, o) == GHOSTTY_SUCCESS, let f else { return nil }
            defer { ghostty_formatter_free(f) }
            var buf: UnsafeMutablePointer<UInt8>?
            var len = 0
            guard ghostty_formatter_format_alloc(f, nil, &buf, &len) == GHOSTTY_SUCCESS, let buf else { return nil }
            defer { ghostty_free(nil, buf, len) }
            return Data(bytes: buf, count: len)
        }
    }

    func feed(_ data: Data) {
        guard let terminal, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            ghostty_terminal_vt_write(terminal, p, raw.count)
        }
    }

    func resize(cols: Int, rows: Int) {
        guard let terminal, cols > 0, rows > 0, cols != self.cols || rows != self.rows else { return }
        self.cols = cols; self.rows = rows
        _ = ghostty_terminal_resize(terminal, UInt16(clamping: cols), UInt16(clamping: rows), 0, 0)
    }

    func attachSnapshot() -> Data? {
        guard var body = format(emit: GHOSTTY_FORMATTER_FORMAT_VT, full: true) else { return nil }
        // Start from a clean, homed screen; the formatter's output paints rows, then restores the
        // cursor, style and modes.
        var out = Data("\u{1b}[0m\u{1b}[H\u{1b}[2J".utf8)
        out.append(body); body = Data()
        return out
    }

    func screenText() -> String {
        guard let d = format(emit: GHOSTTY_FORMATTER_FORMAT_PLAIN, full: false) else { return "" }
        return String(decoding: d, as: UTF8.self)
    }

    func takeStatus() -> ProgramStatus? { defer { box.status = nil }; return box.status }

    var memoryBytes: Int {
        guard let terminal else { return 0 }
        var u = GhosttyTerminalMemoryUsage()
        u.size = MemoryLayout<GhosttyTerminalMemoryUsage>.size
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &u) == GHOSTTY_SUCCESS else { return 0 }
        return Int(u.primary_resident_bytes + u.alternate_resident_bytes)
    }
}
