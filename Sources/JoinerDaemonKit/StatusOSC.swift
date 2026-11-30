import Foundation
import JoinerProtocol

/// One decoded Program Status Protocol message (`OSC 7501`).
public struct ProgramStatus: Sendable, Equatable {
    public enum State: String, Sendable {
        case idle, working, done, blocked, error, clear
        /// `OSC 7501 ; ?`: the program asks whether the terminal supports the protocol. It reports
        /// nothing until it gets the reply (Claude Code does this).
        case probe
    }
    public enum Kind: String, Sendable { case permission, question, auth }

    public var state: State
    public var kind: Kind?
    public var app: String?
    public var message: String?
    public var title: String?
    public var progress: Int?
    public var id: String?

    public init(state: State, kind: Kind? = nil, app: String? = nil, message: String? = nil,
                title: String? = nil, progress: Int? = nil, id: String? = nil) {
        self.state = state; self.kind = kind; self.app = app; self.message = message
        self.title = title; self.progress = progress; self.id = id
    }

    /// Parses the payload after `ESC ] 7501 ;`, for example `state=blocked:kind=permission:msg=<base64>`.
    public static func parse(fields payload: String) -> ProgramStatus? {
        if payload.first == "?" { return ProgramStatus(state: .probe) }
        var dict: [String: String] = [:]
        for part in payload.split(separator: ":", omittingEmptySubsequences: true) {
            guard let eq = part.firstIndex(of: "=") else { continue }
            dict[String(part[..<eq])] = String(part[part.index(after: eq)...])
        }
        guard let raw = dict["state"], let state = State(rawValue: raw.lowercased()) else { return nil }
        return ProgramStatus(
            state: state, kind: dict["kind"].flatMap { Kind(rawValue: $0.lowercased()) }, app: dict["app"],
            message: dict["msg"].flatMap(decode), title: dict["title"].flatMap(decode),
            progress: dict["progress"].flatMap { Int($0) }, id: dict["id"])
    }

    /// What a supporting terminal answers to a probe.
    public static let probeReply = Data("\u{1b}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1b}\\".utf8)

    static func decode(_ b64: String) -> String? {
        var s = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        guard let d = Data(base64Encoded: s), !d.isEmpty else { return nil }
        // Line breaks become spaces (words would run together otherwise); other controls go.
        let text = String(decoding: d, as: UTF8.self)
            .unicodeScalars.compactMap { u -> String? in
                if u == "\n" || u == "\r" || u == "\t" { return " " }
                return u.value >= 0x20 && u.value != 0x7f ? String(u) : nil
            }.joined()
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        // A card title, not a document: cap what a program can put on the phone's lock screen.
        return t.count > maxMessageLength ? String(t.prefix(maxMessageLength - 1)) + "…" : t
    }

    static let maxMessageLength = 200
}

/// A desktop notification a program asked its terminal to show: `OSC 9 ; <body>` (iTerm2 style) or
/// `OSC 777 ; notify ; <title> ; <body>` (urxvt style, what Claude Code sends to Ghostty).
public struct TerminalNotification: Sendable, Equatable {
    public var title: String?
    public var body: String

    /// The payload after `ESC ] 9 ;`. ConEmu uses the same number for other things (`9;4` is taskbar
    /// progress, which Claude Code sends while it works): a payload that starts with one of its
    /// subcommand numbers is not a notification.
    static func parse(osc9 payload: String) -> TerminalNotification? {
        let head = payload.prefix { $0 != ";" }
        if let n = Int(head), (1...12).contains(n) { return nil }
        return clean(payload).map { TerminalNotification(title: nil, body: $0) }
    }

    /// The payload after `ESC ] 777 ;`. Only `notify` is a notification.
    static func parse(osc777 payload: String) -> TerminalNotification? {
        let parts = payload.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "notify" else { return nil }
        let title = clean(String(parts[1]))
        let body = parts.count > 2 ? clean(String(parts[2])) : nil
        // A title alone is the whole message.
        guard let text = body ?? title else { return nil }
        return TerminalNotification(title: body == nil ? nil : title, body: text)
    }

    /// One line of printable text, capped: it may end up on a phone's lock screen.
    static func clean(_ s: String) -> String? {
        let text = s.unicodeScalars.map { u -> String in
            if u == "\n" || u == "\r" || u == "\t" { return " " }
            return u.value >= 0x20 && u.value != 0x7f && !(0x80...0x9f).contains(u.value) ? String(u) : ""
        }.joined().trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.count > AgentNotification.textCap ? String(text.prefix(AgentNotification.textCap - 1)) + "…" : text
    }
}

/// Stateful scanner for OSC 7501 status reports and OSC 9 / OSC 777 notifications in a PTY byte
/// stream. Sequences may be split across reads; both BEL and ESC \ terminate; every other OSC (titles,
/// hyperlinks, clipboard) is skipped without being buffered. Feed every chunk in order.
public struct ProgramStatusScanner: Sendable {
    /// The spec caps a sequence at 4096 bytes.
    public static let maxLength = 4096
    private static let statusPrefix = Array("7501;".utf8)
    private static let notifyPrefix = Array("777;".utf8)
    private static let osc9Prefix = Array("9;".utf8)
    private static let prefixes = [statusPrefix, notifyPrefix, osc9Prefix]
    private static let longestPrefix = 5

    private enum Mode { case ground, esc, osc, oscEsc, skip, skipEsc }
    private var mode: Mode = .ground
    private var buffer: [UInt8] = []
    private var notifications: [TerminalNotification] = []

    public init() {}

    /// The notifications seen since the last call, oldest first.
    public mutating func takeNotifications() -> [TerminalNotification] {
        defer { notifications.removeAll() }
        return notifications
    }

    public mutating func feed(_ data: Data) -> [ProgramStatus] {
        var out: [ProgramStatus] = []
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i < bytes.count {
                if mode == .ground {
                    // Fast path: jump to the next ESC.
                    guard let base = bytes.baseAddress,
                          let p = memchr(base + i, 0x1B, bytes.count - i) else { return }
                    i = base.distance(to: p.assumingMemoryBound(to: UInt8.self)) + 1
                    mode = .esc
                    continue
                }
                step(bytes[i], &out)
                i += 1
            }
        }
        return out
    }

    private mutating func step(_ b: UInt8, _ out: inout [ProgramStatus]) {
        switch mode {
        case .ground: break
        case .esc:
            if b == 0x5D { mode = .osc; buffer.removeAll(keepingCapacity: true) }
            else if b == 0x1B { mode = .esc }
            else { mode = .ground }
        case .osc:
            switch b {
            case 0x07: finish(&out)
            case 0x1B: mode = .oscEsc
            case 0x18, 0x1A: reset()
            default:
                buffer.append(b)
                if buffer.count <= Self.longestPrefix {
                    if !couldBeWanted { skipRest() }
                } else if buffer.count > Self.maxLength {
                    skipRest()
                }
            }
        case .oscEsc:
            if b == 0x5C { finish(&out) }
            else { buffer.removeAll(keepingCapacity: true); mode = .esc; step(b, &out) }   // ESC without `\` aborted the OSC
        case .skip:
            if b == 0x07 { reset() } else if b == 0x1B { mode = .skipEsc } else if b == 0x18 || b == 0x1A { reset() }
        case .skipEsc:
            if b == 0x5C { reset() } else { mode = .esc; step(b, &out) }
        }
    }

    private mutating func skipRest() { buffer.removeAll(keepingCapacity: true); mode = .skip }
    private mutating func reset() { buffer.removeAll(keepingCapacity: true); mode = .ground }

    /// Whether the bytes so far still agree with one of the sequences this scanner reads.
    private var couldBeWanted: Bool {
        Self.prefixes.contains { p in
            let n = min(p.count, buffer.count)
            return buffer.prefix(n).elementsEqual(p.prefix(n))
        }
    }

    private func payload(after prefix: [UInt8]) -> String? {
        guard buffer.count > prefix.count, buffer.prefix(prefix.count).elementsEqual(prefix) else { return nil }
        return String(decoding: buffer.dropFirst(prefix.count), as: UTF8.self)
    }

    private mutating func finish(_ out: inout [ProgramStatus]) {
        defer { reset() }
        if let p = payload(after: Self.statusPrefix) {
            if let s = ProgramStatus.parse(fields: p) { out.append(s) }
        } else if let p = payload(after: Self.notifyPrefix) {
            if let n = TerminalNotification.parse(osc777: p) { notifications.append(n) }
        } else if let p = payload(after: Self.osc9Prefix) {
            if let n = TerminalNotification.parse(osc9: p) { notifications.append(n) }
        }
    }
}
