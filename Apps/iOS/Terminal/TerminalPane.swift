import SwiftUI
import UIKit
import SwiftTerm
import JoinerProtocol
import JoinerCore

/// The agent's terminal, laid out for the phone. Bytes come from the link; keys typed on the system
/// keyboard or the key bar go to the PTY with `.sendInput` (the bar hides when the Mac refuses them).
///
/// The agent draws for the Mac's window (often 120 to 200 columns), and the phone never resizes the PTY.
/// A terminal the phone's width wrapped every long line, and a TUI that redraws by moving the cursor up a
/// counted number of lines then painted over the wrong ones, which is what made it unreadable. Here the
/// bytes go into an off-screen terminal wider than any Mac window, so they land where the agent meant,
/// and its lines are shown as text that wraps at the phone's width, with the agent's colours.
struct TerminalPane: View {
    var link: any MacLink
    var session: Session

    @Environment(\.agentLinks) private var agentLinks
    @Environment(\.openURL) private var openURL
    @State private var preview: FileChips.PreviewTarget?
    @State private var textWidth: CGFloat = 0

    @Environment(\.scenePhase) private var scenePhase
    @State private var mirror = TerminalMirror()
    @State private var attempt = 0
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var pinned = true
    @State private var userScrolling = false
    @AppStorage(TerminalFont.key) private var fontSize = TerminalFont.defaultSize
    @ScaledMetric(relativeTo: .body) private var typeScale = 1.0
    @State private var pinchBase: Double?
    @State private var input = TerminalInput()
    @Binding var typing: Bool
    @Binding var draft: String
    var canSuggest: Bool

    private var acceptsKeys: Bool {
        link.store.connected && !link.isReadOnly && input.refusal == nil && SessionPresentation.isRunning(session)
    }

    private var commands: [String] {
        guard !typing, canSuggest, session.state == .ready || session.state == .done else { return [] }
        switch session.harnessID {
        case "claude": return ["/usage", "/model", "/compact", "/resume"]
        case "codex": return ["/status", "/model", "/compact", "/resume"]
        default: return []
        }
    }

    private struct Edge: Equatable { var near: Bool; var height: CGFloat }

    var body: some View {
        VStack(spacing: 8) {
            screen
            if link.isReadOnly {
                // Known from the Mac's welcome, so the bar never shows only to be refused.
                Text("This phone is watch only.").font(.footnote).foregroundStyle(JC.text2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let why = input.refusal {
                Text(why).font(.footnote).foregroundStyle(JC.text2).frame(maxWidth: .infinity, alignment: .leading)
            } else if acceptsKeys {
                TerminalKeyBar(input: input, typing: $typing, draft: $draft, commands: commands,
                               working: session.state == .working, applicationCursor: mirror.applicationCursor,
                               bracketedPaste: mirror.bracketedPaste)
            }
        }
        .background {
            // Takes the system keyboard's keys while typing is on; draws nothing.
            if acceptsKeys {
                TerminalKeyCatcher(focused: $typing) { input.type($0) }.frame(width: 1, height: 1).opacity(0)
            }
        }
        .onAppear { input.target(store: link.store, sessionID: session.id) }
        .onChange(of: session.id) { _, id in input.target(store: link.store, sessionID: id) }
        .onChange(of: acceptsKeys) { _, allowed in
            if !allowed { typing = false; input.discardKeys() }
        }
        .onDisappear { typing = false; input.discardKeys() }
        // The Mac allowed this phone again: a refusal from while it was watch only no longer holds.
        .onChange(of: link.isReadOnly) { _, on in if !on { input.clearRefusal() } }
    }

    private var screen: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                // Rows keep their absolute line number as identity, so output that scrolls the buffer
                // moves rows instead of changing every one of them.
                ForEach(mirror.lines) { row in
                    if row.line.isRule {
                        // Rules and box edges are drawn the Mac's width: one clipped line, never three wrapped ones.
                        Text(row.line.text).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            .frame(maxWidth: .infinity, alignment: .leading).clipped()
                    } else {
                        Text(row.line.text).frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            // Beside long-press selection, scrolling and pinch: a tap on a link, path or title opens it.
                            .simultaneousGesture(SpatialTapGesture().onEnded { tap(row: row, at: $0.location) })
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
            .font(.system(size: TerminalFont.points(fontSize, scale: typeScale), design: .monospaced))
            .foregroundStyle(TerminalMirror.foreground)
            .textSelection(.enabled)
            .padding(.horizontal, 10).padding(.vertical, 8)
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        .scrollIndicators(.visible)
        .onScrollPhaseChange { _, phase in
            userScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
        }
        .onScrollGeometryChange(for: Edge.self) { g in
            Edge(near: g.visibleRect.maxY >= g.contentSize.height - 60, height: g.contentSize.height)
        } action: { old, new in
            if userScrolling { pinned = new.near } else if new.near { pinned = true }
            if pinned, !userScrolling, new.height != old.height { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: mirror.revision) { _, _ in if pinned, !userScrolling { position.scrollTo(edge: .bottom) } }
        .simultaneousGesture(
            MagnifyGesture()
                .onChanged { v in
                    let base = pinchBase ?? fontSize
                    pinchBase = base
                    fontSize = TerminalFont.clamped(base * v.magnification)
                }
                .onEnded { _ in pinchBase = nil }
        )
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { placeholder }
        .overlay(alignment: .bottomTrailing) {
            if !pinned {
                Button { withAnimation(.snappy) { position.scrollTo(edge: .bottom) } } label: {
                    Image(systemName: "arrow.down").font(.footnote.weight(.semibold)).padding(10)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .foregroundStyle(JC.text)
                .padding(10)
                .accessibilityLabel("Jump to latest")
            }
        }
        .task(id: "\(session.runKey)#\(attempt)") {
            pinned = true
            await mirror.run(link.terminal(session.id))
        }
        .accessibilityLabel("Terminal output for \(session.title)")
        .sheet(item: $preview) { FilePreviewView(sessionID: session.id, path: $0.path) }
        // No painting while the app is in the background or this view is off screen; one repaint on return.
        .onChange(of: scenePhase, initial: true) { _, phase in mirror.setActive(phase == .active) }
        .onAppear { mirror.setActive(scenePhase == .active) }
        .onDisappear { mirror.setActive(false) }
    }

    /// A tap on a line. The line is laid out again at the font and width the screen drew it in to find the
    /// character under the finger (SwiftUI gives a tap's place, not its character). A tap on a blank, or
    /// where nothing is linked, does nothing.
    private func tap(row: TerminalRow, at point: CGPoint) {
        guard !agentLinks.busy, textWidth > 0,
              let offset = TerminalHit.offset(in: row.line.plain, at: point, width: textWidth,
                                              size: TerminalFont.points(fontSize, scale: typeScale)) else { return }
        if let address = row.line.address(at: offset) {
            if case .showcase? = LinkTapBuilder.fallback(for: address) {
                agentLinks.open(LinkTarget(kind: .web, url: address))   // a saved page opens in the app
            } else if agentLinks.available { agentLinks.resolve(LinkTap(address: address)) }
            else if let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") { openURL(url) }
            else if address.lowercased().hasPrefix("file://"), case .file(let path)? = LinkTapBuilder.fallback(for: address) {
                preview = FileChips.PreviewTarget(path: path)
            }
            return
        }
        if let token = LinkTapBuilder.token(in: row.line.plain, at: offset), case .showcase(let id)? = LinkTapBuilder.fallback(for: token) {
            agentLinks.open(LinkTarget(kind: .web, url: SavedPage.linkScheme + "://" + id))   // a saved page opens in the app
        } else if agentLinks.available {
            let rows = mirror.lines.map(\.line.plain)
            guard let at = mirror.lines.firstIndex(where: { $0.id == row.id }),
                  let tap = LinkTapBuilder.tap(rows: rows, row: at, offset: offset) else { return }
            agentLinks.resolve(tap)
        } else if let token = LinkTapBuilder.token(in: row.line.plain, at: offset), let found = LinkTapBuilder.fallback(for: token) {
            switch found {
            case .web(let url): openURL(url)
            case .file(let path): preview = FileChips.PreviewTarget(path: path)
            case .showcase(let id): agentLinks.open(LinkTarget(kind: .web, url: SavedPage.linkScheme + "://" + id))
            }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if mirror.lines.isEmpty {
            if mirror.ended {
                VStack(spacing: 10) {
                    Text("No terminal output from the Mac.").font(.subheadline).foregroundStyle(JC.text2)
                    Button("Try again") { attempt += 1 }.font(.subheadline.weight(.semibold)).foregroundStyle(JC.accent)
                }
            } else {
                ProgressView().tint(JC.text2)
            }
        }
    }
}

/// Finds the character at a point in a line drawn as wrapping monospaced text.
enum TerminalHit {
    /// The UTF-16 offset of the character under `point`, or nil when the point is past the text or on a blank.
    static func offset(in text: String, at point: CGPoint, width: CGFloat, size: CGFloat) -> Int? {
        guard !text.isEmpty, width > 0 else { return nil }
        let storage = NSTextStorage(string: text, attributes: [.font: UIFont.monospacedSystemFont(ofSize: size, weight: .regular)])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        var fraction: CGFloat = 0
        let index = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: &fraction)
        guard index < storage.length else { return nil }
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        let box = layout.boundingRect(forGlyphRange: glyphs, in: container)
        guard point.x >= box.minX - 2, point.x <= box.maxX + 2 else { return nil }
        return index
    }
}

/// The terminal text size, shared by pinch (here) and the Settings slider through `@AppStorage`. The
/// phone only changes how big the mirrored text is drawn: the PTY keeps the Mac's size, so no resize is sent.
enum TerminalFont {
    static let key = "terminalFontSize"
    static let defaultSize = 14.0
    static let range = 11.0...22.0

    static func clamped(_ size: Double) -> Double { min(range.upperBound, max(range.lowerBound, size.rounded())) }

    /// The size drawn: the chosen size times the Dynamic Type factor, which grows it up to 30 percent
    /// and never shrinks it below the chosen size.
    static func points(_ size: Double, scale: CGFloat) -> CGFloat {
        CGFloat(clamped(size)) * min(1.3, max(1, scale))
    }
}

/// One terminal line ready to draw.
struct TerminalLine: Sendable, Equatable {
    var text: AttributedString
    /// Only box-drawing characters: drawn on one clipped line.
    var isRule: Bool
    var isBlank: Bool
    /// The characters shown, as plain text, for finding what a tap points at.
    var plain = ""
    /// Terminal hyperlinks (OSC 8) in the line.
    var links: [Link] = []

    struct Link: Sendable, Equatable {
        /// UTF-16 offsets into `plain`.
        var range: Range<Int>
        var address: String
    }

    /// The hyperlink at a UTF-16 offset of `plain`.
    func address(at offset: Int) -> String? { links.first { $0.range.contains(offset) }?.address }
}

/// A line with its identity: the absolute line number in the terminal's buffer, which doesn't change
/// when the buffer scrolls.
struct TerminalRow: Sendable, Identifiable {
    var id: Int
    var line: TerminalLine
    /// Hash of the line's cells and attributes.
    var key: Int
}

/// What the engine drew at one point: the rows, how many chunks it had been fed, and a hash of the
/// rows' identities and contents, so the mirror can tell "nothing changed" without comparing text.
struct TerminalSnapshot: Sendable {
    var revision: Int
    var signature: Int
    var rows: [TerminalRow]
    var applicationCursor = false
    var bracketedPaste = false
}

/// Feeds one session's terminal stream into a `TerminalEngine` and publishes its lines, at most every
/// 120 ms while output flows and not at all while it's quiet, in the background or off screen.
@MainActor
@Observable
final class TerminalMirror {
    nonisolated static let foreground = SwiftUI.Color(red: 0.961, green: 0.961, blue: 0.969)
    /// The terminal's own background, also behind the text size sample in Settings.
    nonisolated static let background = SwiftUI.Color.black

    private(set) var lines: [TerminalRow] = []
    /// Bumps with each new set of lines, for following the end.
    private(set) var revision = 0
    /// The stream finished (the Mac had nothing for this session, or the session ended).
    private(set) var ended = false
    /// The agent's terminal modes as last drawn: arrow keys send `ESC O` in application cursor mode, and
    /// a paste is bracketed when the agent asked for it.
    private(set) var applicationCursor = false
    private(set) var bracketedPaste = false
    @ObservationIgnored private var paint: Task<Void, Never>?
    @ObservationIgnored private var engine: TerminalEngine?
    /// The engine's revision after the newest chunk, and the one the screen shows.
    @ObservationIgnored private var latestRevision = 0
    @ObservationIgnored private var shownRevision = -1
    @ObservationIgnored private var shownSignature: Int?
    @ObservationIgnored private var active = true

    func run(_ stream: AsyncStream<Data>) async {
        let engine = TerminalEngine()
        self.engine = engine
        ended = false
        lines = []
        latestRevision = 0
        shownRevision = -1
        shownSignature = nil
        for await data in stream {
            latestRevision = await engine.feed(data)
            schedulePaint()
        }
        paint?.cancel()
        paint = nil
        if !Task.isCancelled {
            show(await engine.snapshot())
            ended = true
        }
    }

    /// Painting pauses while the scene isn't active or the view is hidden, and catches up on return.
    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        if on { schedulePaint() } else { paint?.cancel(); paint = nil }
    }

    private func schedulePaint() {
        guard active, paint == nil, latestRevision != shownRevision, let engine else { return }
        paint = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let snap = await engine.snapshot()
            guard let self, !Task.isCancelled else { return }
            self.paint = nil
            self.show(snap)
            // Output that came in while this was being drawn.
            self.schedulePaint()
        }
    }

    private func show(_ snap: TerminalSnapshot) {
        shownRevision = snap.revision
        if applicationCursor != snap.applicationCursor { applicationCursor = snap.applicationCursor }
        if bracketedPaste != snap.bracketedPaste { bracketedPaste = snap.bracketedPaste }
        guard snap.signature != shownSignature else { return }
        shownSignature = snap.signature
        lines = snap.rows
        revision &+= 1
    }
}

/// The off-screen terminal. It takes the PTY's real size when the Mac reports it (`CSI 8 ; rows ; cols t`
/// ahead of the replay and on every resize): a TUI moves the cursor by counts that only add up at the size
/// it drew for, and at another height its redraws landed on the wrong lines. Until then (an older Mac) it
/// is wider than any Mac window. Parsing runs off the main thread.
actor TerminalEngine {
    static let cols = 260
    static let rows = 60
    static let scrollback = 1500

    private let sink = Sink()
    private let terminal: Terminal
    /// Lines already turned into text, by content. Most lines don't change between snapshots.
    private var cache: [Int: TerminalLine] = [:]
    /// Lines that have scrolled off the screen, by absolute line number. Nothing writes to them any more
    /// (until the terminal is resized, cleared or switches buffer, which empties this), so they are
    /// converted once and reused instead of being walked and hashed again at every snapshot.
    private var history: [Int: TerminalRow] = [:]
    private var lastTop = 0
    private var lastSaved = 0
    private var lastCols = 0
    private var lastRows = 0
    private var lastAlternate = false
    /// Counts the chunks fed: the mirror compares it with the one it drew instead of comparing lines.
    private(set) var revision = 0
    /// Bytes held back from the end of a chunk because they may be the start of a size report that the
    /// next chunk finishes.
    private var carry: [UInt8] = []

    init() {
        terminal = Terminal(delegate: sink, options: TerminalOptions(cols: Self.cols, rows: Self.rows, scrollback: Self.scrollback))
    }

    /// Takes the size the Mac reported.
    static func applyReportedSize(_ t: Terminal, rows: Int, cols: Int) {
        guard (10...1000).contains(cols), (4...1000).contains(rows), t.cols != cols || t.rows != rows else { return }
        t.resize(cols: cols, rows: rows)
    }

    /// Feeds the bytes, taking each size report (`ESC [ 8 ; rows ; cols t`) where it sits in the stream so
    /// what follows lands at that size. A report cut off at the end of a chunk waits for the next one.
    /// Returns the new revision.
    @discardableResult
    func feed(_ data: Data) -> Int {
        var bytes = carry.isEmpty ? [UInt8](data) : carry + [UInt8](data)
        carry = []
        if let start = Self.incompleteReportStart(bytes) {
            carry = Array(bytes[start...])
            bytes.removeSubrange(start...)
        }
        revision &+= 1
        guard !bytes.isEmpty else { return revision }
        var from = 0
        var i = bytes.startIndex
        while let esc = bytes[i...].firstIndex(of: 0x1B) {
            if let (rows, cols, end) = Self.sizeReport(bytes, at: esc) {
                if esc > from { terminal.feed(byteArray: Array(bytes[from..<esc])) }
                Self.applyReportedSize(terminal, rows: rows, cols: cols)
                from = end
                i = end
            } else {
                i = esc + 1
            }
            if i >= bytes.endIndex { break }
        }
        if from < bytes.endIndex { terminal.feed(byteArray: Array(bytes[from...])) }
        return revision
    }

    /// Where a size report that the bytes end in the middle of starts: `ESC`, `[`, `8`, `;`, digits, `;`,
    /// digits, with no final `t` yet. Nil when the bytes don't end that way.
    static func incompleteReportStart(_ b: [UInt8]) -> Int? {
        // A whole report is at most 1 + 3 + 5 + 1 + 5 + 1 bytes: look only at the last few.
        guard let esc = b.lastIndex(of: 0x1B), b.count - esc <= 16 else { return nil }
        var state = 0   // 0 `[`, 1 `8`, 2 `;`, 3 first number, 4 second number
        var digits = 0
        for byte in b[(esc + 1)...] {
            switch state {
            case 0: guard byte == 0x5B else { return nil }; state = 1
            case 1: guard byte == 0x38 else { return nil }; state = 2
            case 2: guard byte == 0x3B else { return nil }; state = 3; digits = 0
            case 3:
                if (0x30...0x39).contains(byte), digits < 5 { digits += 1 }
                else if byte == 0x3B, digits > 0 { state = 4; digits = 0 }
                else { return nil }
            default:
                if (0x30...0x39).contains(byte), digits < 5 { digits += 1 } else { return nil }   // a `t` completes it
            }
        }
        return esc
    }

    /// `ESC [ 8 ; <rows> ; <cols> t` at `i`: the size and the index just past it.
    static func sizeReport(_ b: [UInt8], at i: Int) -> (rows: Int, cols: Int, end: Int)? {
        guard i + 6 < b.count, b[i + 1] == 0x5B, b[i + 2] == 0x38, b[i + 3] == 0x3B else { return nil }
        var j = i + 4
        var nums = [0, 0]
        for k in 0..<2 {
            let start = j
            while j < b.count, (0x30...0x39).contains(b[j]), j - start < 5 { nums[k] = nums[k] * 10 + Int(b[j] - 0x30); j += 1 }
            guard j > start, j < b.count else { return nil }
            if k == 0 { guard b[j] == 0x3B else { return nil }; j += 1 }
        }
        guard b[j] == 0x74 else { return nil }   // t
        return (nums[0], nums[1], j + 1)
    }

    /// The absolute number of the oldest line the buffer still holds (SwiftTerm counts it up as old lines
    /// are trimmed). Found by probing `getScrollInvariantLine`, which answers nil outside the buffer.
    private func firstLineNumber() -> Int {
        func valid(_ r: Int) -> Bool { terminal.getScrollInvariantLine(row: r) != nil }
        var t = lastTop
        if !valid(t) {
            if valid(0) { t = 0 } else {
                var probes = 0
                while !valid(t), probes < 1_000_000 { t += 1; probes += 1 }
                if !valid(t) { return lastTop }
            }
        }
        while t > 0, valid(t - 1) { t -= 1 }
        return t
    }

    /// Every line from the top of the scrollback to the bottom of the screen, blank runs folded to one.
    /// Only the lines still on the screen are walked and hashed; the ones above are reused by line number.
    func snapshot() -> TerminalSnapshot {
        let rows = terminal.rows
        let cols = terminal.cols
        // Lines above `yDisp` are scrollback, the `rows` from there are the screen.
        let saved = terminal.buffer.yDisp
        let alternate = terminal.isCurrentBufferAlternate
        let top = firstLineNumber()
        if cols != lastCols || rows != lastRows || alternate != lastAlternate || top < lastTop || saved < lastSaved {
            history.removeAll(keepingCapacity: true)
        }
        // A cheap check that the line numbers still mean what they did: three cached lines are re-read.
        if !history.isEmpty, saved > 0 {
            for lineNo in [top, top + saved / 2, top + saved - 1] {
                guard let cached = history[lineNo] else { continue }
                guard let line = terminal.getScrollInvariantLine(row: lineNo), Self.cells(line).0 == cached.key else {
                    history.removeAll(keepingCapacity: true)
                    break
                }
            }
        }
        lastTop = top; lastSaved = saved; lastCols = cols; lastRows = rows; lastAlternate = alternate

        var out: [TerminalRow] = []
        out.reserveCapacity(min(saved + rows, 2000))
        var fresh: [Int: TerminalLine] = [:]
        for i in 0..<(saved + rows) {
            let lineNo = top + i
            let row: TerminalRow
            if i < saved, let cached = history[lineNo] {
                row = cached
            } else {
                guard let line = terminal.getScrollInvariantLine(row: lineNo) else { continue }
                let (key, cells) = Self.cells(line)
                let converted = cache[key] ?? Self.convert(cells)
                fresh[key] = converted
                row = TerminalRow(id: lineNo, line: converted, key: key)
                if i < saved { history[lineNo] = row }
            }
            if row.line.isBlank, out.last?.line.isBlank ?? true { continue }
            out.append(row)
        }
        cache = fresh
        // Drop the lines the buffer has trimmed.
        if history.count > saved + 256 { history = history.filter { $0.key >= top } }
        while out.last?.line.isBlank == true { out.removeLast() }
        var hasher = Hasher()
        for r in out { hasher.combine(r.id); hasher.combine(r.key) }
        return TerminalSnapshot(revision: revision, signature: hasher.finalize(), rows: out,
                                applicationCursor: terminal.applicationCursor, bracketedPaste: terminal.bracketedPasteMode)
    }

    private struct Cell { var ch: Character; var attr: Attribute; var link: String? }

    private static func cells(_ line: BufferLine) -> (Int, [Cell]) {
        let n = line.getTrimmedLength()
        var cells: [Cell] = []
        cells.reserveCapacity(n)
        var h = Hasher()
        for i in 0..<n {
            let cd = line[i]
            if cd.width == 0 { continue }   // the second half of a wide character
            var ch = cd.getCharacter()
            if ch == "\u{0}" { ch = " " }
            let link = cd.hasPayload ? Self.hyperlinkAddress(cd.getPayload()) : nil
            cells.append(Cell(ch: ch, attr: cd.attribute, link: link))
            h.combine(ch)
            h.combine(cd.attribute)
            h.combine(link)
        }
        return (h.finalize(), cells)
    }

    /// A cell's OSC 8 payload is `params;uri` (`id=x;https://...`): the address is what follows the first `;`.
    private static func hyperlinkAddress(_ payload: Any?) -> String? {
        guard let text = payload as? String, let semi = text.firstIndex(of: ";") else { return nil }
        let address = String(text[text.index(after: semi)...])
        return address.isEmpty ? nil : address
    }

    private static let verticalEdges: Set<Character> = ["│", "┃", "║", "╎", "╏", "┆", "┇", "┊", "┋"]

    private static func isBoxDrawing(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value, c.unicodeScalars.count == 1 else { return false }
        return (0x2500...0x257F).contains(v)
    }

    private static func convert(_ input: [Cell]) -> TerminalLine {
        var cells = input
        // Trailing blanks on the default background are padding to the Mac's width.
        func trimTrailingSpaces() {
            while let last = cells.last, last.ch == " ", last.attr.bg == .defaultInvertedColor, !last.attr.style.contains(.inverse) {
                cells.removeLast()
            }
        }
        trimTrailingSpaces()
        // A box's right edge sits at the Mac's width: drop it and the padding before it.
        if let last = cells.last, verticalEdges.contains(last.ch), cells.count >= 3,
           cells[cells.count - 2].ch == " " {
            cells.removeLast()
            trimTrailingSpaces()
        }
        let visible = cells.filter { $0.ch != " " }
        if visible.isEmpty { return TerminalLine(text: AttributedString(" "), isRule: false, isBlank: true) }
        let isRule = visible.count >= 8 && visible.allSatisfy { isBoxDrawing($0.ch) }

        var text = AttributedString()
        var run = ""
        var runAttr = cells[0].attr
        var runLink = cells[0].link
        var plain = ""
        var links: [TerminalLine.Link] = []
        var spanStart = 0
        var offset = 0
        func flush() {
            guard !run.isEmpty else { return }
            text += styled(run, runAttr, linked: runLink != nil)
            run = ""
        }
        func closeSpan() {
            if let runLink, offset > spanStart { links.append(TerminalLine.Link(range: spanStart..<offset, address: runLink)) }
            spanStart = offset
        }
        for c in cells {
            if c.attr != runAttr || c.link != runLink {
                flush()
                if c.link != runLink { closeSpan() }
                runAttr = c.attr
                runLink = c.link
            }
            run.append(c.ch)
            plain.append(c.ch)
            offset += c.ch.utf16.count
        }
        flush()
        closeSpan()
        return TerminalLine(text: text, isRule: isRule, isBlank: false, plain: plain, links: links)
    }

    private static func styled(_ s: String, _ a: Attribute, linked: Bool = false) -> AttributedString {
        var out = AttributedString(a.style.contains(.invisible) ? String(repeating: " ", count: s.count) : s)
        var fg = color(a.fg)
        var bg = color(a.bg)
        if a.style.contains(.inverse) {
            let f = fg ?? TerminalMirror.foreground
            fg = bg ?? SwiftUI.Color.black
            bg = f
        }
        if let fg { out.foregroundColor = a.style.contains(.dim) ? fg.opacity(0.6) : fg }
        else if a.style.contains(.dim) { out.foregroundColor = TerminalMirror.foreground.opacity(0.6) }
        if let bg { out.backgroundColor = bg }
        var intent: InlinePresentationIntent = []
        if a.style.contains(.bold) { intent.insert(.stronglyEmphasized) }
        if a.style.contains(.italic) { intent.insert(.emphasized) }
        if !intent.isEmpty { out.inlinePresentationIntent = intent }
        if a.style.contains(.underline) || linked { out.underlineStyle = .single }
        if a.style.contains(.crossedOut) { out.strikethroughStyle = .single }
        return out
    }

    /// The 16 ANSI colours, tuned for a black background and the app's palette.
    private static let ansi16: [(Double, Double, Double)] = [
        (0, 0, 0), (1.0, 0.412, 0.380), (0.188, 0.820, 0.345), (1.0, 0.839, 0.039),
        (0.392, 0.627, 1.0), (0.855, 0.561, 1.0), (0.392, 0.824, 1.0), (0.82, 0.82, 0.84),
        (0.5, 0.5, 0.52), (1.0, 0.541, 0.502), (0.357, 0.898, 0.518), (1.0, 0.878, 0.4),
        (0.541, 0.706, 1.0), (0.898, 0.659, 1.0), (0.604, 0.890, 1.0), (1, 1, 1),
    ]

    private static func color(_ c: Attribute.Color) -> SwiftUI.Color? {
        switch c {
        case .defaultColor, .defaultInvertedColor:
            return nil
        case .trueColor(let r, let g, let b):
            return SwiftUI.Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
        case .ansi256(let code):
            let n = Int(code)
            if n < 16 { let (r, g, b) = ansi16[n]; return SwiftUI.Color(red: r, green: g, blue: b) }
            if n >= 232 { let v = Double(8 + 10 * (n - 232)) / 255; return SwiftUI.Color(red: v, green: v, blue: v) }
            let levels: [Double] = [0, 95, 135, 175, 215, 255]
            let i = n - 16
            return SwiftUI.Color(red: levels[i / 36] / 255, green: levels[(i / 6) % 6] / 255, blue: levels[i % 6] / 255)
        }
    }

    /// Answers nothing: this is a mirror of the Mac's terminal, which answers the agent's queries itself.
    private final class Sink: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }
}

// MARK: Input

/// The bytes a key sends.
enum TerminalKey: Hashable {
    case escape, tab, shiftTab, enter, interrupt, backspace
    case up, down, left, right
    case text(String)

    /// Arrows send `ESC O x` in application cursor mode (full-screen TUIs) and `ESC [ x` otherwise.
    func bytes(applicationCursor: Bool) -> String {
        let arrow = applicationCursor ? "\u{1b}O" : "\u{1b}["
        switch self {
        case .escape: return "\u{1b}"
        case .tab: return "\t"
        case .shiftTab: return "\u{1b}[Z"
        case .enter: return "\r"
        case .interrupt: return "\u{03}"
        case .backspace: return "\u{7f}"
        case .up: return arrow + "A"
        case .down: return arrow + "B"
        case .right: return arrow + "C"
        case .left: return arrow + "D"
        case .text(let t): return t
        }
    }

    /// Control plus a character: letters and `@[\\]^_` become their control codes (Ctrl-A is 0x01).
    /// Anything else is sent as it is.
    static func control(_ text: String) -> String {
        guard let first = text.unicodeScalars.first, text.unicodeScalars.count == 1, first.isASCII else { return text }
        let v = first.value
        switch v {
        case 0x61...0x7A: return String(UnicodeScalar(UInt8(v - 0x60)))
        case 0x40...0x5F: return String(UnicodeScalar(UInt8(v - 0x40)))
        case 0x20: return "\u{0}"
        default: return text
        }
    }

    /// A paste, wrapped in `ESC [ 200 ~` and `ESC [ 201 ~` when the agent asked for bracketed paste, so
    /// its newlines don't submit line by line.
    static func paste(_ text: String, bracketed: Bool) -> String {
        let body = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        return bracketed ? "\u{1b}[200~" + body + "\u{1b}[201~" : body
    }
}

/// Sends keys to one session's terminal in the order they were pressed: one request at a time, with
/// keys pressed meanwhile joined into the next. A refusal from the Mac (a read-only phone, or a Mac that
/// doesn't take keys from phones) stops input and says why.
@MainActor
@Observable
final class TerminalInput {
    /// Why the Mac won't take keys. Nil while it does (or nobody has tried yet).
    private(set) var refusal: String?
    /// Ctrl is held for the next key.
    var control = false
    @ObservationIgnored private var store: ClientStore?
    @ObservationIgnored private var sessionID: SessionID = ""
    @ObservationIgnored private var queued = ""
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var generation = 0

    func target(store: ClientStore, sessionID: SessionID) {
        guard sessionID != self.sessionID || store !== self.store else { return }
        self.store = store
        self.sessionID = sessionID
        queued = ""
        control = false
        sending = false
        refusal = nil
        generation &+= 1
    }

    /// Offers keys again after the Mac lifted a refusal (it made the phone read-only, then undid it).
    func discardKeys() {
        queued = ""
        control = false
        sending = false
        generation &+= 1
    }

    func clearRefusal() {
        refusal = nil
    }

    /// Text from the system keyboard. Return sends Enter; with Ctrl held, a letter sends its control code.
    func type(_ text: String) {
        if text == "\u{7f}" { press(.backspace); return }
        let keyed = text == "\n" ? TerminalKey.enter.bytes(applicationCursor: false) : text
        send(control ? TerminalKey.control(keyed) : keyed)
        control = false
    }

    func press(_ key: TerminalKey, applicationCursor: Bool = false) {
        Haptics.tap()
        send(key.bytes(applicationCursor: applicationCursor))
        control = false
    }

    func send(_ bytes: String) {
        guard refusal == nil, store?.connected == true, !bytes.isEmpty else { return }
        queued += bytes
        drain()
    }

    private func drain() {
        guard !sending, !queued.isEmpty, let store else { return }
        let text = queued, sid = sessionID, gen = generation
        queued = ""
        sending = true
        Task { [weak self] in
            do {
                _ = try await store.request(.sendInput(sessionID: sid, text: text), timeout: .seconds(10))
            } catch let error as ClientStore.RequestError where !ReadableFeedMerge.deliveryUncertain(error) {
                guard let self, self.generation == gen else { return }
                self.discardKeys()
                Haptics.error()
                // Only a phone the Mac won't take keys from stops offering them. Anything else (the agent
                // restarting, input it dropped) loses these keys and the next ones try again.
                let m = error.message.lowercased()
                if m.contains("read-only") || m.contains("not allowed") {
                    self.refusal = "Your Mac doesn't take keys from this phone. \(error.message)"
                }
                return
            } catch {
                guard let self, self.generation == gen else { return }
                // A later Enter must not submit a partial command after a disconnect.
                self.discardKeys()
                Haptics.warning()
                return
            }
            guard let self, self.generation == gen else { return }
            self.sending = false
            self.drain()
        }
    }
}

/// Slash commands populate the draft. The remaining keys go directly to the terminal.
struct TerminalKeyBar: View {
    var input: TerminalInput
    @Binding var typing: Bool
    @Binding var draft: String
    let commands: [String]
    let working: Bool
    var applicationCursor: Bool
    var bracketedPaste: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                key(typing ? "Direct keys · Done" : "Direct keys", on: typing) {
                    Haptics.tap(); typing.toggle()
                }
                .accessibilityHint("Sends each key to the terminal immediately")
                key(working ? "Esc · Interrupt" : "Esc") { input.press(.escape) }
                ForEach(commands, id: \.self) { command in
                    key(command) { if draft.isEmpty { draft = command } }
                        .accessibilityHint("Inserts into the draft for review")
                }
                key("Tab") { input.press(.tab) }
                key("⇧ Tab") { input.press(.shiftTab) }.accessibilityLabel("Shift Tab")
                key("Ctrl", on: input.control) { Haptics.tap(); input.control.toggle() }
                    .accessibilityAddTraits(input.control ? .isSelected : [])
                key("arrow.up", label: "Up") { input.press(.up, applicationCursor: applicationCursor) }
                key("arrow.down", label: "Down") { input.press(.down, applicationCursor: applicationCursor) }
                key("arrow.left", label: "Left") { input.press(.left, applicationCursor: applicationCursor) }
                key("arrow.right", label: "Right") { input.press(.right, applicationCursor: applicationCursor) }
                key("return", label: "Enter") { input.press(.enter) }
                key("^C") { input.press(.interrupt) }
                    .accessibilityLabel("Control C")
                ForEach(1...9, id: \.self) { digit in
                    key(String(digit)) { input.press(.text(String(digit))) }
                }
                key("doc.on.clipboard", label: "Paste") {
                    guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
                    input.press(.text(TerminalKey.paste(text, bracketed: bracketedPaste)))
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollClipDisabled()
    }

    /// A text key ("Esc"), or a symbol key when `label` names it.
    private func key(_ title: String, label: String? = nil, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let label { Image(systemName: title).accessibilityLabel(label) } else { Text(title) }
            }
            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
            .foregroundStyle(on ? JC.onAccent : JC.text)
            .frame(minWidth: 40, minHeight: 36)
            .padding(.horizontal, 4)
            .background(on ? JC.accent : JC.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// An invisible view that takes the system keyboard while `focused`: each typed piece of text, and
/// backspace as DEL (0x7F). No autocorrect, capitals or smart quotes: keys go to the terminal as typed.
struct TerminalKeyCatcher: UIViewRepresentable {
    @Binding var focused: Bool
    var onText: (String) -> Void

    func makeUIView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.onText = onText
        v.onResign = { Task { @MainActor in if focused { focused = false } } }
        return v
    }

    func updateUIView(_ v: CatcherView, context: Context) {
        v.onText = onText
        v.onResign = { Task { @MainActor in if focused { focused = false } } }
        if focused, !v.isFirstResponder { _ = v.becomeFirstResponder() }
        if !focused, v.isFirstResponder { _ = v.resignFirstResponder() }
    }

    final class CatcherView: UIView, UIKeyInput {
        var onText: (String) -> Void = { _ in }
        var onResign: () -> Void = {}

        var autocorrectionType: UITextAutocorrectionType = .no
        var autocapitalizationType: UITextAutocapitalizationType = .none
        var spellCheckingType: UITextSpellCheckingType = .no
        var smartQuotesType: UITextSmartQuotesType = .no
        var smartDashesType: UITextSmartDashesType = .no
        var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
        var keyboardType: UIKeyboardType = .asciiCapable
        var returnKeyType: UIReturnKeyType = .default

        override var canBecomeFirstResponder: Bool { true }
        var hasText: Bool { true }
        func insertText(_ text: String) { onText(text) }
        func deleteBackward() { onText("\u{7f}") }

        override func resignFirstResponder() -> Bool {
            let done = super.resignFirstResponder()
            if done { onResign() }
            return done
        }
    }
}
