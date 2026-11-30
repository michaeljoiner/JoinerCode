import SwiftUI
import UIKit
import JoinerProtocol

// Messages between agents, drawn like Apple Messages and the same way as the Mac: what this side sends
// (this agent's messages to others, and the owner's) on the right in blue with white text, what another
// agent sends on the left in gray with its avatar beside the last bubble of a run and its name above the
// first. Runs group tightly and only the last bubble has a tail. Broadcasts, JoinerCode's notes and its
// digests are plain rows.

enum PeerColor {
    static func of(_ name: String) -> Color {
        if name.lowercased() == "coordinator" { return Color(red: 0.75, green: 0.55, blue: 1.0) }
        if name == "subagent" { return Color(red: 0.37, green: 0.62, blue: 1.0) }
        let palette: [Color] = [JC.accent, JC.green, JC.amber, Color(red: 1, green: 0.54, blue: 0.40),
                                Color(red: 0.94, green: 0.38, blue: 0.57), Color(red: 0.30, green: 0.82, blue: 0.88)]
        let n = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[n % palette.count]
    }
}

/// Where a bubble sits in a run of messages from one sender, worked out once per feed change
/// (`PeerRun.layout`, in `ReadableModel.rebuild`): the name or recipients show on the first, the tail,
/// avatar and delivery on the last.
struct PeerRun: Equatable {
    var first = true
    var last = true
    /// Everyone an outgoing run went to ("shop, mowers"), on its first bubble.
    var recipients: String?
    /// The newest thing this side sent, with nothing answering it yet: "Delivered" under it.
    var delivered = false
}

extension PeerRun {
    /// A gap this long between rows puts a time line between them, as the Mac does.
    static let stampGap: TimeInterval = 600

    static func sender(_ item: ReadableItem) -> String? {
        switch item {
        case .peer(let t): PeerKind.sender(t)
        case .owner: "owner"
        default: nil
        }
    }

    private static func span(_ item: ReadableItem) -> (Date, Date)? {
        switch item {
        case .brief(let t), .owner(let t), .agent(let t), .plan(let t), .question(let t), .proposal(let t), .event(let t), .peer(let t):
            (t.at, t.at)
        case .tools(let ts): ts.first.flatMap { f in ts.last.map { (f.at, $0.at) } }
        }
    }

    /// Runs for every bubble, and the rows that get a time line above them, keyed by item id. Linear.
    static func layout(_ items: [ReadableItem]) -> (runs: [String: PeerRun], stamps: [String: Date]) {
        let senders = items.map(sender)
        var runs: [String: PeerRun] = [:]
        var i = 0
        while i < items.count {
            guard let me = senders[i] else { i += 1; continue }
            var end = i
            while end + 1 < items.count, senders[end + 1] == me { end += 1 }
            var names: [String] = []
            if me == "out" {
                for j in i...end {
                    if case .peer(let t) = items[j], let n = (t.call?.peer ?? t.event?.peer)?.name, !names.contains(n) { names.append(n) }
                }
            }
            for j in i...end {
                runs[items[j].id] = PeerRun(first: j == i, last: j == end, recipients: j == i && !names.isEmpty ? names.joined(separator: ", ") : nil)
            }
            i = end + 1
        }
        delivered: for j in items.indices.reversed() {
            switch items[j] {
            case .agent, .question, .proposal: break delivered
            case .peer(let t):
                guard let s = senders[j] else { continue }
                if s == "out", !t.failed { runs[items[j].id]?.delivered = true }
                break delivered
            case .owner:
                runs[items[j].id]?.delivered = true
                break delivered
            default: continue
            }
        }
        var stamps: [String: Date] = [:]
        var previous: Date?
        for item in items {
            guard let s = span(item) else { continue }
            let (start, end) = s
            if let previous, start.timeIntervalSince(previous) > stampGap { stamps[item.id] = start }
            previous = end
        }
        return (runs, stamps)
    }
}

/// What kind of row a peer turn is.
enum PeerKind: Equatable {
    case digest
    /// Sent to every agent, or a note from JoinerCode itself.
    case notice
    case chat

    static func of(_ peer: ReadablePeer?) -> PeerKind {
        guard let peer else { return .chat }
        if peer.digest == true { return .digest }
        if peer.direction == .outgoing, ["all", "everyone", "*"].contains(peer.name.trimmingCharacters(in: .whitespaces).lowercased()) {
            return .notice
        }
        if peer.direction == .incoming, peer.name == "JoinerCode", peer.agentID == nil { return .notice }
        return .chat
    }

    /// Who a chat bubble is from, for grouping a run; nil for rows that never group.
    static func sender(_ turn: ReadableTurn) -> String? {
        let peer = turn.event?.peer ?? turn.call?.peer
        guard of(peer) == .chat else { return nil }
        if peer?.direction == .outgoing { return "out" }
        return "in:" + (peer?.agentID ?? peer?.name ?? "")
    }
}

// MARK: Messages look

/// The chat's tokens, as on the Mac (`ChatStyle` in ReaderPeers.swift).
enum ChatStyle {
    static let radius: CGFloat = 18
    static let tail: CGFloat = 6
    static let padH: CGFloat = 12
    static let padV: CGFloat = 8
    /// A bubble's widest, as a share of the column.
    static let share: CGFloat = 0.75
    static let avatar: CGFloat = 26
    static let avatarGap: CGFloat = 6
    static let failMark: CGFloat = 20

    static let outgoingDark = Color(red: 0.039, green: 0.518, blue: 1.0)      // #0A84FF
    static let outgoingLight = Color(red: 0.0, green: 0.478, blue: 1.0)       // #007AFF
    static let incomingDark = Color(red: 0.227, green: 0.227, blue: 0.235)    // #3A3A3C
    static let incomingLight = Color(red: 0.914, green: 0.914, blue: 0.922)   // #E9E9EB
    /// Fenced code inside a bubble: one dark panel in both modes.
    static let codePanel = Color(red: 0.11, green: 0.11, blue: 0.118)

    static func fill(outgoing: Bool, _ scheme: ColorScheme) -> Color {
        outgoing ? (scheme == .dark ? outgoingDark : outgoingLight) : (scheme == .dark ? incomingDark : incomingLight)
    }

    static func failed(_ scheme: ColorScheme) -> Color { scheme == .dark ? JC.red : Color(red: 1, green: 0.231, blue: 0.188) }

    /// Links and buttons outside a blue bubble.
    static func link(_ scheme: ColorScheme) -> Color { scheme == .dark ? JC.accent : Color(red: 0, green: 0.376, blue: 0.8) }
}

/// A Messages bubble: a rounded rectangle with, when `tail`, the curl at its bottom corner on the
/// sender's side. One path. Same geometry as the Mac's.
struct ChatBubbleShape: Shape {
    var tail: Bool
    var trailing: Bool
    var radius: CGFloat = ChatStyle.radius
    var tailWidth: CGFloat = ChatStyle.tail

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let bw = w - tailWidth
        let r = max(0, min(radius, h / 2, bw / 2))
        var p = Path()
        p.move(to: CGPoint(x: r, y: 0))
        p.addLine(to: CGPoint(x: bw - r, y: 0))
        p.addArc(tangent1End: CGPoint(x: bw, y: 0), tangent2End: CGPoint(x: bw, y: r), radius: r)
        if tail {
            let k = r / 17
            func pt(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint { CGPoint(x: bw + dx * k, y: h - dy * k) }
            p.addLine(to: pt(0, 10))
            p.addCurve(to: pt(6, 0.83), control1: pt(0, 6.02), control2: pt(2.35, 2.42))
            p.addLine(to: pt(6, 0))
            p.addLine(to: pt(3, 0))
            p.addCurve(to: pt(-7.15, 3.18), control1: pt(-0.7, 0), control2: pt(-4.29, 1.12))
            p.addCurve(to: pt(-17, 0), control1: pt(-10.03, 1.11), control2: pt(-13.47, 0))
        } else {
            p.addLine(to: CGPoint(x: bw, y: h - r))
            p.addArc(tangent1End: CGPoint(x: bw, y: h), tangent2End: CGPoint(x: bw - r, y: h), radius: r)
        }
        p.addLine(to: CGPoint(x: r, y: h))
        p.addArc(tangent1End: CGPoint(x: 0, y: h), tangent2End: CGPoint(x: 0, y: h - r), radius: r)
        p.addLine(to: CGPoint(x: 0, y: r))
        p.addArc(tangent1End: CGPoint(x: 0, y: 0), tangent2End: CGPoint(x: r, y: 0), radius: r)
        p.closeSubpath()
        let flip = trailing ? CGAffineTransform.identity : CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        return p.applying(flip.concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

struct ChatBubbleStyle: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var outgoing: Bool
    var tail: Bool

    func body(content: Content) -> some View {
        content
            .foregroundStyle(outgoing ? Color.white : Color.primary)
            .padding(.vertical, ChatStyle.padV)
            .padding(.leading, ChatStyle.padH + (outgoing ? 0 : ChatStyle.tail))
            .padding(.trailing, ChatStyle.padH + (outgoing ? ChatStyle.tail : 0))
            .background(ChatBubbleShape(tail: tail, trailing: outgoing).fill(ChatStyle.fill(outgoing: outgoing, scheme)))
    }
}

extension View {
    func chatBubble(outgoing: Bool, tail: Bool = true) -> some View { modifier(ChatBubbleStyle(outgoing: outgoing, tail: tail)) }
}

/// Where a message stands, under the last bubble this side sent.
enum ChatDelivery: Equatable {
    case delivered, sending, sent, queued, checking, failed

    init(_ d: ReadableModel.Pending.Delivery) {
        switch d {
        case .sending: self = .sending
        case .sent: self = .sent
        case .queued: self = .queued
        case .checking: self = .checking
        case .delivered: self = .delivered
        case .missing: self = .failed
        }
    }

    var words: String {
        switch self {
        case .delivered: "Delivered"
        case .sending: "Sending…"
        case .sent: "Sent"
        case .queued: "Queued. Sends when the agent can take it."
        case .checking: "Checking whether it arrived"
        case .failed: "Not delivered"
        }
    }
}

struct ChatDeliveryLine: View {
    @Environment(\.colorScheme) private var scheme
    let delivery: ChatDelivery
    /// Why it failed, when the Mac said.
    var reason: String?
    var retry: (() -> Void)?
    var dismiss: (() -> Void)?

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            line
            if delivery == .failed, let reason, !reason.isEmpty {
                Text(reason).font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
        }
    }

    private var line: some View {
        HStack(spacing: 14) {
            if delivery == .failed {
                Text(delivery.words).font(.caption.weight(.medium)).foregroundStyle(ChatStyle.failed(scheme))
                if let retry { Button("Send again", action: retry).font(.caption.weight(.semibold)).foregroundStyle(ChatStyle.link(scheme)) }
            } else {
                Text(delivery.words).font(.caption2.weight(delivery == .delivered ? .semibold : .regular)).foregroundStyle(.secondary)
            }
            if let dismiss, delivery == .failed || delivery == .checking {
                Button("Dismiss", action: dismiss).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

/// The red exclamation beside a bubble that didn't arrive; tapping it sends again when it can.
struct ChatFailMark: View {
    @Environment(\.colorScheme) private var scheme
    var retry: (() -> Void)?

    var body: some View {
        let mark = Image(systemName: "exclamationmark.circle.fill")
            .font(.system(size: ChatStyle.failMark)).foregroundStyle(ChatStyle.failed(scheme))
            .padding(.bottom, 6)
        if let retry {
            Button(action: retry) { mark }.buttonStyle(.plain)
                .accessibilityLabel("Not delivered. Send again")
        } else {
            mark.accessibilityLabel("Not delivered")
        }
    }
}

/// A centered time between messages after a gap: "Today 10:42 AM", "Yesterday 4:05 PM",
/// "Mon, Nov 9 at 9:12 AM".
struct ChatTimestamp: View {
    let date: Date
    var now = Date()

    var body: some View {
        let (day, time) = Self.parts(date, now: now)
        Text("\(Text(day).fontWeight(.semibold)) \(time)")
            .font(.caption2).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("\(day) \(time)")
    }

    static func parts(_ date: Date, now: Date, calendar: Calendar = .current) -> (String, String) {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return ("Today", time) }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return ("Yesterday", time) }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        let day = date.formatted(sameYear ? .dateTime.weekday(.abbreviated).month(.abbreviated).day()
                                          : .dateTime.month(.abbreviated).day().year())
        return (day, "at " + time)
    }
}

/// A bubble's text: inline Markdown in the bubble's inks, fenced code on a dark panel. Parsed once
/// per text and color mode, then cached.
struct ChatText: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let outgoing: Bool

    var body: some View {
        let parts = ChatInk.parts(text, outgoing: outgoing, dark: scheme == .dark)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .text(let a):
                    Text(a).font(.body).lineSpacing(1).fixedSize(horizontal: false, vertical: true)
                case .code(let code):
                    Text(code)
                        .font(.system(.footnote, design: .monospaced)).foregroundStyle(Color(white: 0.9))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 9).padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ChatStyle.codePanel, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }
}

@MainActor enum ChatInk {
    enum Part { case text(AttributedString), code(String) }
    private final class Box { let value: [Part]; init(_ v: [Part]) { value = v } }
    private static let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.countLimit = 400; return c }()

    static func parts(_ text: String, outgoing: Bool, dark: Bool) -> [Part] {
        let key = "\(outgoing ? "o" : "i")\(dark ? "d" : "l")|\(text.hashValue)|\(text.utf8.count)" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        var out: [Part] = []
        var prose: [Substring] = [], code: [Substring] = []
        var inCode = false
        func flushProse() {
            let s = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !s.isEmpty { out.append(.text(inline(s, outgoing: outgoing, dark: dark))) }
            prose = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                if inCode { out.append(.code(code.joined(separator: "\n"))); code = [] } else { flushProse() }
                inCode.toggle()
            } else if inCode { code.append(line) } else { prose.append(line) }
        }
        if inCode { out.append(.code(code.joined(separator: "\n"))) }
        flushProse()
        cache.setObject(Box(out), forKey: key)
        return out
    }

    static func inline(_ s: String, outgoing: Bool, dark: Bool) -> AttributedString {
        var a = (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
        let link: Color = outgoing ? .white : dark ? JC.accent : Color(red: 0, green: 0.376, blue: 0.8)
        let codeFill: Color = outgoing ? Color.black.opacity(0.18) : dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
        for run in a.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                a[run.range].font = .system(.callout, design: .monospaced)
                a[run.range].backgroundColor = codeFill
            }
            if run.link != nil {
                a[run.range].foregroundColor = link
                a[run.range].underlineStyle = .single
            }
        }
        return a
    }
}

/// Messages between agents as chat bubbles. Broadcasts and JoinerCode's notes are plain rows.
struct ReadablePeerCard: View {
    let turn: ReadableTurn
    var run = PeerRun()
    /// This agent's title. Kept for callers; outgoing bubbles are blue whoever sends them.
    var selfName: String?
    @State private var open = false
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .body) private var avatarSize = ChatStyle.avatar

    private var peer: ReadablePeer? { turn.event?.peer ?? turn.call?.peer }
    private var outgoing: Bool { peer?.direction == .outgoing }
    private var failed: Bool { outgoing && turn.failed }
    private var isReport: Bool { peer?.agentID != nil }
    private var name: String { isReport ? "Subagent" : peer?.name ?? "Another agent" }
    private var text: String { outgoing ? (turn.call?.input ?? turn.text) : turn.text }
    private var long: Bool { text.count > 520 || text.split(separator: "\n", omittingEmptySubsequences: false).count > 12 }
    private var time: String { turn.at.formatted(date: .omitted, time: .shortened) }
    private var side: CGFloat { outgoing ? (failed ? ChatStyle.failMark + ChatStyle.avatarGap : 0) : avatarSize + ChatStyle.avatarGap }
    private var textInset: CGFloat { ChatStyle.padH + ChatStyle.tail + side }

    var body: some View {
        switch PeerKind.of(peer) {
        case .digest: ReadableDigestRow(turn: turn)
        case .notice: notice
        case .chat: chat
        }
    }

    /// The first dozen lines while folded, closing a code block the cut lands in.
    private var shown: String {
        guard long, !open else { return text }
        var head = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(12).joined(separator: "\n")
        if head.count > 520 { head = String(head.prefix(520)) + "…" }
        return head
    }

    private var bubbleText: some View {
        VStack(alignment: .leading, spacing: 6) {
            ChatText(text: shown, outgoing: outgoing)
                .textSelection(.enabled)
            if long {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    HStack(spacing: 4) {
                        Text(open ? "Show less" : "Show more")
                        Image(systemName: open ? "chevron.up" : "chevron.down").imageScale(.small)
                    }
                    .font(.footnote.weight(.semibold))
                }
                .foregroundStyle(outgoing ? Color.white : ChatStyle.link(scheme))
                .buttonStyle(.plain)
            }
        }
    }

    private var chat: some View {
        VStack(alignment: outgoing ? .trailing : .leading, spacing: 3) {
            if run.first {
                Text(outgoing ? "to " + (run.recipients ?? name) : name)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .padding(outgoing ? .trailing : .leading, textInset)
            }
            PeerWidth(share: ChatStyle.share, trailing: outgoing, extra: side) {
                HStack(alignment: .bottom, spacing: ChatStyle.avatarGap) {
                    if !outgoing {
                        if run.last { avatar } else { Color.clear.frame(width: avatarSize, height: 1) }
                    }
                    bubbleText.chatBubble(outgoing: outgoing, tail: run.last)
                    if failed { ChatFailMark() }
                }
            }
            if outgoing, run.last, failed || run.delivered {
                ChatDeliveryLine(delivery: failed ? .failed : .delivered)
                    .padding(.trailing, textInset).padding(.top, 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
        .contextMenu {
            Button("Copy Message", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
            if failed, let why = turn.call?.output, !why.isEmpty { Text(why) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel((isReport ? "Subagent report: " : outgoing ? "Message to \(run.recipients ?? name): " : "Message from \(name): ")
                            + text + (failed ? ". Not delivered." : "") + ", " + time)
    }

    private var avatar: some View {
        let tint = PeerColor.of(isReport ? "subagent" : name)
        return ZStack {
            if isReport {
                RoundedRectangle(cornerRadius: avatarSize * 0.3, style: .continuous).fill(tint)
                Image(systemName: "arrow.triangle.branch").font(.caption2.weight(.bold)).foregroundStyle(.white)
            } else {
                Circle().fill(tint)
                Text(String(name.first.map(Character.init) ?? "?").uppercased())
                    .font(.caption.weight(.bold)).foregroundStyle(.white)
            }
        }
        .frame(width: avatarSize, height: avatarSize)
        .accessibilityHidden(true)
    }

    /// A message to every agent, or a note from JoinerCode: a plain row, not a bubble.
    private var notice: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: outgoing ? "megaphone" : "info.circle").font(.footnote).foregroundStyle(JC.text2)
                Text(outgoing ? "Sent to every agent" : "From JoinerCode").font(.footnote.weight(.semibold)).foregroundStyle(JC.text2)
                Text(time).font(.caption).foregroundStyle(JC.text2.opacity(0.8))
                Spacer(minLength: 0)
                if failed { Text("Not delivered").font(.caption.weight(.medium)).foregroundStyle(JC.red) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(ChatInk.inline(shown, outgoing: false, dark: true)).font(.subheadline).foregroundStyle(JC.text)
                    .textSelection(.enabled)
                if long {
                    Button(open ? "Show less" : "Show more") { withAnimation(.snappy(duration: 0.2)) { open.toggle() } }
                        .font(.footnote.weight(.semibold)).foregroundStyle(JC.accent).buttonStyle(.plain)
                }
            }
            .padding(.leading, 23)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contextMenu { Button("Copy Message", systemImage: "doc.on.doc") { UIPasteboard.general.string = text } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel((outgoing ? "Message to every agent: " : "Note from JoinerCode: ") + text)
    }
}

/// Places its child at one edge, at most `share` of the proposed width plus `extra` for an avatar or mark.
struct PeerWidth: Layout {
    var share: CGFloat
    var trailing: Bool
    var extra: CGFloat = 0

    private func limit(_ w: CGFloat) -> CGFloat { min(w, w * share + extra) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let sub = subviews.first else { return .zero }
        let w = proposal.width ?? 320
        let s = sub.sizeThatFits(ProposedViewSize(width: limit(w), height: nil))
        return CGSize(width: w, height: s.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let sub = subviews.first else { return }
        let s = sub.sizeThatFits(ProposedViewSize(width: limit(bounds.width), height: nil))
        sub.place(at: CGPoint(x: trailing ? bounds.maxX - s.width : bounds.minX, y: bounds.minY),
                  proposal: ProposedViewSize(width: s.width, height: s.height))
    }
}

struct ReadableDigestRow: View {
    let turn: ReadableTurn
    @State private var open = false

    private var lines: [String] {
        turn.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }.filter { !$0.isEmpty }
    }

    var body: some View {
        let lines = self.lines
        Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Image(systemName: "bell").font(.caption).foregroundStyle(JC.text2)
                    Text("Update").font(.footnote.weight(.semibold)).foregroundStyle(JC.text2)
                    if !open, let first = lines.first {
                        Text(first).font(.footnote).foregroundStyle(JC.text2.opacity(0.8)).lineLimit(1)
                    }
                    if !open, lines.count > 1 {
                        Text("+\(lines.count - 1)").font(.caption2.weight(.semibold)).foregroundStyle(JC.text2)
                            .padding(.horizontal, 5).background(Capsule().fill(Color.white.opacity(0.08)))
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(JC.text2)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                if open {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                        Text(l).font(.footnote).foregroundStyle(JC.text.opacity(0.85))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 21)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Update for the coordinator: " + lines.joined(separator: ". "))
    }
}
