import SwiftUI
import AppKit
import JoinerProtocol
import JoinerCore

// Rich Reader views for messages, fenced code blocks, GFM tables, blockquotes, inline images, and
// system/peer/plan events. Driven purely by `ReadableTurn` and `CommitLatticeMarkdown` blocks, so
// every harness (Claude, Codex, Antigravity, OpenCode, Pi, Gemini, ACP) renders identically.

/// Horizontal scroll container that ALWAYS forwards vertical mouse-wheel / trackpad scrolls up to
/// the outer `NSTableView`, preventing the classic macOS nested-`NSScrollView` scroll stall.
struct ReaderHorizontalScroller<Content: View>: NSViewRepresentable {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeNSView(context: Context) -> PassthroughHorizontalScrollView {
        let scroll = PassthroughHorizontalScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .allowed
        scroll.verticalScrollElasticity = .none

        let host = NSHostingView(rootView: content)
        host.sizingOptions = .intrinsicContentSize
        scroll.documentView = host
        return scroll
    }

    func updateNSView(_ scroll: PassthroughHorizontalScrollView, context: Context) {
        if let host = scroll.documentView as? NSHostingView<Content> {
            host.rootView = content
            let size = host.fittingSize
            if size.width > 0, size.height > 0 {
                host.frame = NSRect(origin: .zero, size: size)
            }
        }
        scroll.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PassthroughHorizontalScrollView, context: Context) -> CGSize? {
        guard let host = nsView.documentView as? NSHostingView<Content> else { return nil }
        host.rootView = content
        let intrinsic = host.fittingSize
        let width = proposal.width.map { min($0, max(1, intrinsic.width)) } ?? intrinsic.width
        return CGSize(width: max(1, width), height: max(1, ceil(intrinsic.height)))
    }
}

final class PassthroughHorizontalScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let docWidth = documentView?.bounds.width ?? 0
        let canScrollHorizontally = docWidth > contentView.bounds.width + 1
        let isMostlyVertical = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
        if !canScrollHorizontally || isMostlyVertical {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// Opens only web and mail links (audit R9). Any other URL scheme is ignored.
private struct SafeReaderLinks: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                NSWorkspace.shared.open(url)
            }
            return .handled
        })
    }
}

/// Renders a list of `JoinerCore.MarkdownBlock`s as native blocks: syntax-highlighted code cards
/// with language bar and Copy, bordered GFM tables, left-railed blockquotes, crisp hairlines,
/// headings, task/nested lists, and inline local images.
struct ReaderMarkdownBlocksView: View {
    let blocks: [JoinerCore.MarkdownBlock]
    let dark: Bool
    let scale: CGFloat
    var baseDirectory: String? = nil
    var onOpenLocalImage: ((String) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(14)) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                blockView(block, isFirst: idx == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SafeReaderLinks())
    }

    @ViewBuilder
    private func blockView(_ block: JoinerCore.MarkdownBlock, isFirst: Bool) -> some View {
        switch block.kind {
        case .codeBlock(let lang):
            ReaderCodeBlockCard(block: block, language: lang, dark: dark, scale: scale)

        case .table:
            if let table = MarkdownTable.parse(block.raw) {
                ReaderMarkdownTableCard(table: table, raw: block.raw, dark: dark, scale: scale)
            } else {
                cachedTextBlock(block)
            }

        case .blockquote:
            ReaderBlockquoteView(block: block, dark: dark, scale: scale)

        case .thematicBreak:
            Rectangle()
                .fill(QI.separator)
                .frame(height: QI.Metric.hairline)
                .padding(.vertical, JC.z(4))

        case .heading(let level):
            cachedTextBlock(block, lineSpacing: JC.z(3))
                .padding(.top, isFirst ? 0 : JC.z(level <= 2 ? 10 : 5))
                .accessibilityAddTraits(.isHeader)

        case .list:
            ReaderListBlockView(raw: block.raw, dark: dark, scale: scale)

        case .paragraph:
            proseOrImageBlock(block)
        }
    }

    @ViewBuilder
    private func cachedTextBlock(_ block: JoinerCore.MarkdownBlock, lineSpacing: CGFloat = JC.z(6)) -> some View {
        let attr = ReaderRenderCache.shared.render(block: block, dark: dark, scale: scale).attributed
        Text(AttributedString(attr))
            .lineSpacing(lineSpacing)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func proseOrImageBlock(_ block: JoinerCore.MarkdownBlock) -> some View {
        let extracted = MarkdownImageRef.extract(from: block.raw)
        if extracted.images.isEmpty {
            cachedTextBlock(block)
        } else {
            VStack(alignment: .leading, spacing: JC.z(10)) {
                if !extracted.cleaned.isEmpty {
                    let temp = JoinerCore.MarkdownBlock(
                        id: block.id + "-txt",
                        kind: block.kind,
                        raw: extracted.cleaned,
                        contentHash: block.contentHash,
                        committed: false
                    )
                    let attr = ReaderRenderer.buildAttributed(for: temp, dark: dark, scale: scale)
                    Text(AttributedString(attr))
                        .lineSpacing(JC.z(6))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(extracted.images) { ref in
                    ReaderMarkdownImageView(ref: ref, baseDirectory: baseDirectory, onOpenLocalImage: onOpenLocalImage)
                }
            }
        }
    }
}

// MARK: Native list block (true hanging indents, crisp bullets, ordered numbers, task checklists)

struct ReaderListBlockView: View {
    struct Item: Equatable, Identifiable {
        enum Kind: Equatable {
            case bullet
            case ordered(String)
            case task(checked: Bool)
        }

        let id: Int
        let depth: Int
        let kind: Kind
        var text: String
    }

    let raw: String
    let dark: Bool
    let scale: CGFloat

    var body: some View {
        let items = Self.parse(raw)
        let bodySize = QI.Typo.Size.readerBody * scale
        let fg = ReaderRenderer.ink(QI.Hex.text, dark: dark)
        let muted = ReaderRenderer.ink(QI.Hex.textMuted, dark: dark)

        VStack(alignment: .leading, spacing: JC.z(9)) {
            ForEach(items) { item in
                let isChecked: Bool = if case .task(let c) = item.kind { c } else { false }
                let attr = ReaderRenderer.inlineAttributed(
                    item.text,
                    size: bodySize,
                    color: isChecked ? muted : fg,
                    dark: dark,
                    scale: scale
                )
                HStack(alignment: .top, spacing: JC.z(10)) {
                    markerView(item)
                        .frame(minWidth: JC.z(18), alignment: .trailing)
                    Text(AttributedString(attr))
                        .lineSpacing(JC.z(5.5))
                        .strikethrough(isChecked, color: QI.textMuted.opacity(0.6))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(item.depth) * JC.z(22))
            }
        }
        .padding(.vertical, JC.z(2))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func markerView(_ item: Item) -> some View {
        switch item.kind {
        case .bullet:
            Group {
                if item.depth == 0 {
                    Circle()
                        .fill(QI.textMuted.opacity(0.75))
                        .frame(width: JC.z(5), height: JC.z(5))
                } else if item.depth == 1 {
                    Circle()
                        .strokeBorder(QI.textMuted.opacity(0.75), lineWidth: 1.2)
                        .frame(width: JC.z(5.5), height: JC.z(5.5))
                } else {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(QI.textMuted.opacity(0.65))
                        .frame(width: JC.z(4.5), height: JC.z(4.5))
                }
            }
            .padding(.top, JC.z(7.5))

        case .ordered(let number):
            Text(number)
                .font(JC.ui(QI.Typo.Size.readerBody - 1, weight: .medium).monospacedDigit())
                .foregroundStyle(QI.textMuted)
                .padding(.top, JC.z(1))

        case .task(let checked):
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(JC.ui(QI.Typo.Size.row))
                .foregroundStyle(checked ? QI.done : QI.textMuted.opacity(0.75))
                .padding(.top, JC.z(3))
        }
    }

    nonisolated static func parse(_ raw: String) -> [Item] {
        var items: [Item] = []
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let expanded = rawLine.replacingOccurrences(of: "\t", with: "    ")
            let spaces = expanded.prefix { $0 == " " }.count
            let trimmed = expanded.dropFirst(spaces)
            guard !trimmed.isEmpty else { continue }
            let depth = min(4, spaces / 2)

            if let first = trimmed.first, first == "-" || first == "*" || first == "+", trimmed.dropFirst().first == " " {
                let rest = trimmed.dropFirst(2)
                if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
                    items.append(Item(id: items.count, depth: depth, kind: .task(checked: true), text: String(rest.dropFirst(4))))
                } else if rest.hasPrefix("[ ] ") {
                    items.append(Item(id: items.count, depth: depth, kind: .task(checked: false), text: String(rest.dropFirst(4))))
                } else {
                    items.append(Item(id: items.count, depth: depth, kind: .bullet, text: String(rest)))
                }
                continue
            }

            let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
            if !digits.isEmpty, digits.count <= 4 {
                let afterDigits = trimmed.dropFirst(digits.count)
                if let punct = afterDigits.first, punct == "." || punct == ")", afterDigits.dropFirst().first == " " {
                    items.append(Item(id: items.count, depth: depth, kind: .ordered(String(digits) + "."),
                                      text: String(afterDigits.dropFirst(2))))
                    continue
                }
            }

            // Continuation line indented under the previous item.
            if !items.isEmpty {
                items[items.count - 1].text += " " + String(trimmed)
            } else {
                items.append(Item(id: items.count, depth: depth, kind: .bullet, text: String(trimmed)))
            }
        }
        return items
    }
}

// MARK: Code block card

struct ReaderCodeBlockCard: View {
    let block: JoinerCore.MarkdownBlock
    let language: String?
    let dark: Bool
    let scale: CGFloat

    @State private var copied = false
    @State private var wrapLines = false

    private var code: String { ReaderRenderer.codeBlockBody(from: block.raw) }
    private var lineCount: Int {
        guard !code.isEmpty else { return 0 }
        return code.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
    }
    private var languageLabel: String {
        let l = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return l.isEmpty ? "text" : l.lowercased()
    }

    var body: some View {
        let highlighted = ReaderRenderCache.shared.render(block: block, dark: dark, scale: scale).attributed
        VStack(alignment: .leading, spacing: 0) {
            // Header strip: language + optional line count + wrap toggle + copy
            HStack(spacing: JC.z(8)) {
                Text(languageLabel)
                    .font(JC.mono(QI.Typo.Size.chip, weight: .medium))
                    .foregroundStyle(QI.textMuted)
                if lineCount >= 12 {
                    Text("\(lineCount) lines")
                        .font(QI.Typo.chip)
                        .foregroundStyle(QI.textMuted.opacity(0.7))
                }
                Spacer(minLength: 0)
                Button { wrapLines.toggle() } label: {
                    Image(systemName: wrapLines ? "text.alignleft" : "arrow.right.to.line.compact")
                        .font(JC.ui(QI.Typo.Size.chip))
                        .foregroundStyle(wrapLines ? QI.accent : QI.textMuted)
                        .frame(width: JC.z(22), height: JC.z(20))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(wrapLines ? "Scroll long lines horizontally" : "Wrap long lines")
                Button(action: copyCode) {
                    HStack(spacing: JC.z(4)) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(JC.ui(QI.Typo.Size.chip, weight: .medium))
                            .foregroundStyle(copied ? QI.done : QI.textMuted)
                        Text(copied ? "Copied" : "Copy")
                            .font(QI.Typo.chip)
                            .foregroundStyle(copied ? QI.done : QI.textMuted)
                    }
                    .padding(.horizontal, JC.z(6))
                    .frame(height: JC.z(20))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy code")
            }
            .padding(.horizontal, JC.z(10))
            .frame(height: JC.z(28))
            .background(QI.panel)
            Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline)

            if wrapLines {
                Text(AttributedString(highlighted))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, JC.z(12))
                    .padding(.vertical, JC.z(10))
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(AttributedString(highlighted))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(.horizontal, JC.z(12))
                        .padding(.vertical, JC.z(10))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ReaderHorizontalScroller {
                        Text(AttributedString(highlighted))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(.horizontal, JC.z(12))
                            .padding(.vertical, JC.z(10))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(QI.inset)
        .clipShape(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
            .strokeBorder(QI.separator, lineWidth: 1))
    }

    private func copyCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: Markdown table card

struct ReaderMarkdownTableCard: View {
    let table: MarkdownTable
    let raw: String
    let dark: Bool
    let scale: CGFloat

    @State private var hovering = false
    @State private var copied = false

    private var cellSize: CGFloat { (QI.Typo.Size.row + 0.5) * scale }
    /// Widest a cell's text runs before it wraps.
    static let maxCellWidth: CGFloat = 300

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tableCard(tableGrid)
            tableCard(ReaderHorizontalScroller { tableGrid })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tableCard<Inner: View>(_ inner: Inner) -> some View {
        inner
            .background(QI.inset.opacity(dark ? 0.65 : 0.45))
            .clipShape(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
                .strokeBorder(QI.separator, lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                if hovering || copied {
                    Button(action: copyTable) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(JC.ui(QI.Typo.Size.chip, weight: .medium))
                            .foregroundStyle(copied ? QI.done : QI.textMuted)
                            .frame(width: JC.z(22), height: JC.z(22))
                            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel))
                            .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(JC.z(4))
                    .help("Copy table as Markdown")
                }
            }
            .onHover { hovering = $0 }
    }

    private func attributed(_ text: String, header: Bool) -> NSAttributedString {
        ReaderRenderer.inlineAttributed(text, size: cellSize, weight: header ? .semibold : .regular,
                                        color: ReaderRenderer.ink(QI.Hex.text, dark: dark), dark: dark, scale: scale)
    }

    /// Each column's text width: its widest cell on one line, capped at `maxCellWidth` (longer cells wrap).
    /// Fixed up front so the grid knows how tall a wrapped row is.
    private var columnWidths: [CGFloat] {
        let cap = JC.z(Self.maxCellWidth)
        let count = max(table.headers.count, table.rows.map(\.count).max() ?? 0)
        return (0..<count).map { col in
            var w: CGFloat = 0
            if col < table.headers.count { w = attributed(table.headers[col], header: true).size().width }
            for row in table.rows where col < row.count { w = max(w, attributed(row[col], header: false).size().width) }
            return min(cap, ceil(w) + 1)
        }
    }

    private var tableGrid: some View {
        let widths = columnWidths
        return Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            // Header row
            GridRow {
                ForEach(Array(table.headers.enumerated()), id: \.offset) { col, header in
                    cellView(header, col: col, header: true, width: widths[col])
                        .gridColumnAlignment(horizontalAlignment(for: col))
                }
            }
            .background(QI.panel)

            // Body rows
            ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                Rectangle()
                    .fill(rowIdx == 0 ? QI.separator : QI.separator.opacity(0.5))
                    .frame(height: QI.Metric.hairline)
                    .gridCellUnsizedAxes(.horizontal)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { col, value in
                        cellView(value, col: col, header: false, width: col < widths.count ? widths[col] : JC.z(Self.maxCellWidth))
                    }
                }
                .background(rowIdx % 2 == 1 ? QI.text.opacity(dark ? 0.025 : 0.02) : Color.clear)
            }
        }
        .fixedSize(horizontal: true, vertical: true)
    }

    private func cellView(_ text: String, col: Int, header: Bool, width: CGFloat) -> some View {
        let attr = attributed(text, header: header)
        let align = Alignment(horizontal: horizontalAlignment(for: col), vertical: .top)
        // A long cell wraps at `maxCellWidth` instead of pushing the table past the column, and every
        // cell fills its column and row so the header and stripe shading cover the whole row.
        return Text(AttributedString(attr))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(textAlignment(for: col))
            .frame(width: width, alignment: align)
            .padding(.horizontal, JC.z(12))
            .padding(.vertical, JC.z(header ? 8 : 6.5))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: align)
            .overlay(alignment: .leading) {
                if col > 0 {
                    Rectangle().fill(QI.separator.opacity(0.4)).frame(width: QI.Metric.hairline)
                }
            }
    }

    private func horizontalAlignment(for col: Int) -> HorizontalAlignment {
        guard col < table.alignments.count else { return .leading }
        switch table.alignments[col] {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    private func textAlignment(for col: Int) -> TextAlignment {
        guard col < table.alignments.count else { return .leading }
        switch table.alignments[col] {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    private func copyTable() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(raw, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: Blockquote

struct ReaderBlockquoteView: View {
    let block: JoinerCore.MarkdownBlock
    let dark: Bool
    let scale: CGFloat

    var body: some View {
        let cleaned = block.raw.split(separator: "\n", omittingEmptySubsequences: false).map {
            let s = $0.drop(while: { $0 == " " })
            return s.hasPrefix(">") ? String(s.dropFirst()).trimmingCharacters(in: .whitespaces) : String(s)
        }.joined(separator: "\n")
        let fg = ReaderRenderer.ink(QI.Hex.textMuted, dark: dark)
        let attr = ReaderRenderer.inlineAttributed(
            cleaned,
            size: QI.Typo.Size.readerBody * scale,
            color: fg,
            paragraph: ReaderRenderer.bodyParagraph(scale: scale),
            dark: dark,
            scale: scale
        )
        HStack(alignment: .top, spacing: JC.z(10)) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(QI.accent.opacity(0.5))
                .frame(width: 3)
            Text(AttributedString(attr))
                .lineSpacing(JC.z(6))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, JC.z(6))
        .padding(.leading, JC.z(4))
        .padding(.trailing, JC.z(10))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel.opacity(0.6)))
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: Local & Markdown Images

struct ReaderMarkdownImageView: View {
    let ref: MarkdownImageRef
    let baseDirectory: String?
    var onOpenLocalImage: ((String) -> Void)?

    var body: some View {
        if let localPath = ReaderImageCache.resolveLocalPath(ref.source, baseDirectory: baseDirectory) {
            ReaderLocalImageCard(path: localPath, caption: ref.alt.isEmpty ? nil : ref.alt) {
                onOpenLocalImage?(localPath)
            }
        } else if let url = URL(string: ref.source), let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme) {
            // Respect audit R9: never fetch untrusted remote URLs silently; offer a clean clickable pill.
            Button { NSWorkspace.shared.open(url) } label: {
                HStack(spacing: JC.z(6)) {
                    Image(systemName: "photo").font(QI.Typo.secondary).foregroundStyle(QI.accent)
                    Text(ref.alt.isEmpty ? ref.source : ref.alt)
                        .font(QI.Typo.secondary).foregroundStyle(QI.accent).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "arrow.up.right").font(JC.ui(JC.Size.micro)).foregroundStyle(QI.textMuted)
                }
                .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(6))
                .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel))
                .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help(ref.source)
        } else {
            HStack(spacing: JC.z(6)) {
                Image(systemName: "photo").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                Text(ref.alt.isEmpty ? (ref.source as NSString).lastPathComponent : ref.alt)
                    .font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
            }
            .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(6))
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel))
            .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        }
    }
}

struct ReaderLocalImageCard: View {
    let path: String
    var caption: String? = nil
    var maxHeight: CGFloat = 240
    let onOpen: () -> Void
    @State private var loaded: NSImage?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let loaded {
                    let ratio = loaded.size.height > 0 ? loaded.size.width / loaded.size.height : 1.4
                    let h = min(maxHeight, max(96, loaded.size.height))
                    let w = min(460, max(96, h * ratio))
                    Image(nsImage: loaded)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: w, maxHeight: h)
                        .onTapGesture(perform: onOpen)
                        .help("Open image")
                } else {
                    RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                        .fill(JC.Fill.skeleton)
                        .frame(width: 220, height: 140)
                        .overlay { if failed { Image(systemName: "photo").foregroundStyle(QI.textMuted) } }
                }
            }
            if let caption, !caption.isEmpty {
                Text(caption)
                    .font(QI.Typo.secondary)
                    .foregroundStyle(QI.textMuted)
                    .lineLimit(2)
                    .padding(.horizontal, JC.z(10))
                    .padding(.vertical, JC.z(6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(QI.panel)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
            .strokeBorder(QI.separator, lineWidth: 1))
        .task(id: path) {
            if let hit = ReaderImageCache.shared.cached("file:" + path) { loaded = hit; return }
            loaded = await ReaderImageCache.shared.localImage(path: path)
            failed = loaded == nil
        }
    }
}

/// Horizontal strip of mixed local file paths and wire `ReadableImage` thumbnails (used on owner bubbles
/// and tool steps across all harnesses).
struct ReaderLocalThumb: View {
    let path: String
    let onOpen: () -> Void
    @State private var loaded: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let loaded {
                let ratio = loaded.size.height > 0 ? loaded.size.width / loaded.size.height : 1
                let w = min(320, max(60, ReaderThumb.height * ratio))
                Image(nsImage: loaded).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: w, height: ReaderThumb.height)
                    .onTapGesture(perform: onOpen)
                    .help((path as NSString).lastPathComponent)
            } else {
                RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.skeleton)
                    .frame(width: ReaderThumb.height, height: ReaderThumb.height)
                    .overlay { if failed { Image(systemName: "photo").foregroundStyle(JC.secondary) } }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        .task(id: path) {
            if let hit = ReaderImageCache.shared.cached("file:" + path) { loaded = hit; return }
            loaded = await ReaderImageCache.shared.localImage(path: path)
            failed = loaded == nil
        }
    }
}

// MARK: Owner message bubble

/// Your message: a blue bubble on the right, like a sent iMessage, at most `maxBubbleFraction` of the
/// column wide. Hover shows Copy to the bubble's left as an overlay, so hovering never changes the
/// row's size or moves the bubble.
struct ReaderOwnerTurnView: View {
    let turn: ReadableTurn
    let actions: ReaderActions
    @State private var hovering: Bool
    @State private var copied = false

    /// `hovering` starts the row as if under the pointer (tests compare both).
    init(turn: ReadableTurn, actions: ReaderActions, hovering: Bool = false) {
        self.turn = turn
        self.actions = actions
        _hovering = State(initialValue: hovering)
    }

    /// The widest a bubble gets, as a share of the conversation column.
    static let maxBubbleFraction: CGFloat = 0.72
    static let topPadding: CGFloat = 12
    static let bottomPadding: CGFloat = 6
    static let bubblePaddingX: CGFloat = 14
    static let bubblePaddingY: CGFloat = 9

    private var split: ReadableAttachments.Split { ReadableAttachments.split(turn.text) }
    private var localPaths: [String] {
        split.paths.filter { FileManager.default.fileExists(atPath: $0) }
    }
    private var transcriptImages: [ReadableImage] { turn.images ?? [] }

    var body: some View {
        let gap = JC.z(6)
        ReaderBubbleLayout(fraction: Self.maxBubbleFraction) {
            bubble
                .overlay(alignment: .bottomLeading) {
                    ReaderHoverCopyButton(copied: copied, title: nil, help: "Copy message", action: copyMessage)
                        .alignmentGuide(.leading) { $0[.trailing] + gap }
                        .opacity(hovering || copied ? 1 : 0)
                        .allowsHitTesting(hovering || copied)
                }
        }
        .padding(.top, JC.z(Self.topPadding))
        .padding(.bottom, JC.z(Self.bottomPadding))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            if !localPaths.isEmpty || !transcriptImages.isEmpty {
                ReaderHorizontalScroller {
                    HStack(spacing: JC.z(8)) {
                        ForEach(localPaths, id: \.self) { path in
                            ReaderLocalThumb(path: path) {
                                actions.openOwnerImages(localPaths: localPaths, transcriptImages: transcriptImages,
                                                        selected: "f:" + path, turn: turn)
                            }
                        }
                        ForEach(transcriptImages) { img in
                            ReaderThumb(turn: turn, image: img, actions: actions)
                        }
                    }
                }
                .frame(height: ReaderThumb.height)
            }
            if !split.text.isEmpty {
                Text(verbatim: split.text)
                    .font(QI.Typo.readerBody)
                    .lineSpacing(JC.z(3))
                    .foregroundStyle(QI.onOwnerBubble)
                    .tint(QI.onOwnerBubble)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, JC.z(Self.bubblePaddingX))
        .padding(.vertical, JC.z(Self.bubblePaddingY))
        .background(RoundedRectangle(cornerRadius: JC.z(QI.Metric.radiusBubble), style: .continuous).fill(QI.ownerBubble))
    }

    private func copyMessage() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(split.text.isEmpty ? turn.text : split.text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

/// Lays one child at the trailing edge, offered at most `fraction` of the width it is given; the
/// child keeps its own (hugging) width below that. Takes the full width and the child's height, so
/// the table measures exactly what it shows.
struct ReaderBubbleLayout: Layout {
    var fraction: CGFloat

    private func childProposal(_ width: CGFloat) -> ProposedViewSize {
        ProposedViewSize(width: max(0, (width * fraction).rounded(.down)), height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? child.sizeThatFits(.unspecified).width / fraction
        let size = child.sizeThatFits(childProposal(width))
        return CGSize(width: width, height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(childProposal(bounds.width))
        child.place(at: CGPoint(x: bounds.maxX - size.width, y: bounds.minY), anchor: .topLeading,
                    proposal: ProposedViewSize(width: size.width, height: size.height))
    }
}

/// Copy as the hover bar shows it: muted text and icon like the time beside it, no fill. The words
/// brighten under the pointer; "Copied" in the done color after a click.
struct ReaderHoverCopyButton: View {
    let copied: Bool
    /// "Copy" beside the icon, or nil for the icon alone.
    let title: String?
    let help: String
    let action: () -> Void
    @State private var over = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: JC.z(4)) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(JC.ui(QI.Typo.Size.chip))
                if let title {
                    Text(copied ? "Copied" : title)
                        .font(QI.Typo.chip)
                }
            }
            .foregroundStyle(copied ? QI.done : (over ? QI.text : QI.textMuted))
            .frame(height: JC.z(ReaderAgentTurnView.barHeight))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over = $0 }
        .help(help)
    }
}

// MARK: Agent message turn

struct ReaderAgentTurnView: View {
    let turn: ReadableTurn
    let blocks: [JoinerCore.MarkdownBlock]
    let dark: Bool
    let scale: CGFloat
    let actions: ReaderActions

    @State private var hovering: Bool
    @State private var copied = false

    /// `hovering` starts the row as if under the pointer (tests compare both).
    init(turn: ReadableTurn, blocks: [JoinerCore.MarkdownBlock], dark: Bool, scale: CGFloat, actions: ReaderActions,
         hovering: Bool = false) {
        self.turn = turn; self.blocks = blocks; self.dark = dark; self.scale = scale; self.actions = actions
        _hovering = State(initialValue: hovering)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            ReaderMarkdownBlocksView(
                blocks: blocks,
                dark: dark,
                scale: scale,
                baseDirectory: actions.baseDirectory,
                onOpenLocalImage: { path in actions.openLocalImage(path, in: turn) }
            )
            if let images = turn.images, !images.isEmpty {
                ReaderImageStrip(turn: turn, images: images, actions: actions)
            }
        }
        // Copy, the time and "Streaming" sit in the bottom margin instead of below it, so a reply takes
        // no extra height for them and doesn't change height when it finishes.
        .padding(.top, JC.z(6))
        .padding(.bottom, JC.z(Self.barHeight))
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottomLeading) { bar }
        .onHover { hovering = $0 }
    }

    static let barHeight: CGFloat = 18

    @ViewBuilder private var bar: some View {
        Group {
            if turn.streaming == true {
                HStack(spacing: JC.z(6)) {
                    Circle()
                        .fill(QI.accent)
                        .frame(width: JC.z(6), height: JC.z(6))
                    Text("Streaming")
                        .font(QI.Typo.chip)
                        .foregroundStyle(QI.textMuted)
                }
            } else {
                HStack(spacing: JC.z(8)) {
                    ReaderHoverCopyButton(copied: copied, title: "Copy", help: "Copy reply as Markdown", action: copyMarkdown)
                    Text(turn.at.formatted(date: .omitted, time: .shortened))
                        .font(QI.Typo.chip)
                        .foregroundStyle(QI.textMuted.opacity(0.7))
                    Spacer(minLength: 0)
                }
                .opacity(hovering || copied ? 1 : 0)
                .allowsHitTesting(hovering || copied)
            }
        }
        .frame(height: JC.z(Self.barHeight))
    }

    private func copyMarkdown() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(turn.text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: Event rows (peer, plan, command, compact, duration, model/mode, warnings/errors)

struct ReaderEventRowView: View {
    let turn: ReadableTurn
    let resetsAt: Date?
    let actions: ReaderActions

    var body: some View {
        if ReaderUsageLimit.matches(turn) {
            ReaderUsageLimitCard(turn: turn, resetsAt: resetsAt)
        } else if let planItems = Self.parseACPPlan(turn) {
            ReaderTodoChecklistCard(title: "Plan", items: planItems)
                .padding(.vertical, JC.z(4))
        } else {
            eventBody
                .padding(.vertical, JC.z(3))
        }
    }

    @ViewBuilder
    private var eventBody: some View {
        let style = turn.event?.style ?? .info
        switch style {
        case .peer:
            peerCard
        case .compact:
            compactRow
        case .command:
            commandRow
        case .warning, .error:
            calloutRow(isError: style == .error)
        case .duration, .model, .mode, .interrupt:
            pillRow(symbol: Self.symbol(for: style))
        case .hook, .recap, .notification, .info, .notice:
            expandableNoteRow(symbol: Self.symbol(for: style))
        }
    }

    private var peerCard: some View {
        let peer = turn.event?.peer
        let isDigest = peer?.digest == true
        let sender = peer?.name ?? "Agent"
        let open = actions.state.isOpen(turn.id)
        return VStack(alignment: .leading, spacing: JC.z(6)) {
            HStack(spacing: JC.z(6)) {
                Image(systemName: isDigest ? "sparkles" : "arrow.down.left.circle")
                    .font(QI.Typo.secondary)
                    .foregroundStyle(isDigest ? QI.coordinator : QI.accent)
                Text(isDigest ? "Digest" : "From \(sender)")
                    .font(QI.Typo.chip)
                    .foregroundStyle(QI.text)
                Spacer(minLength: 0)
                if let subID = peer?.agentID {
                    Button("Open") { actions.openSubagent(subID) }
                        .buttonStyle(NeedCardButtonStyle(filled: false))
                }
            }
            Text(verbatim: turn.text)
                .font(QI.Typo.row)
                .foregroundStyle(QI.text)
                .lineLimit(open ? nil : 6)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if turn.text.count > 360 || turn.text.split(separator: "\n").count > 6 {
                Button(open ? "Show less" : "Show more") { actions.toggle(turn.id, row: turn.id) }
                    .buttonStyle(.plain)
                    .font(QI.Typo.chip)
                    .foregroundStyle(QI.accent)
            }
        }
        .padding(.horizontal, JC.z(12))
        .padding(.vertical, JC.z(8))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var compactRow: some View {
        let hasBody = turn.event?.body?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let open = actions.state.isOpen(turn.id)
        return VStack(alignment: .leading, spacing: JC.z(6)) {
            HStack(spacing: JC.z(10)) {
                Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline)
                Button {
                    if hasBody { actions.toggle(turn.id, row: turn.id) }
                } label: {
                    HStack(spacing: JC.z(5)) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(JC.ui(JC.Size.micro))
                        Text(turn.text.isEmpty ? "Conversation compacted" : turn.text)
                            .font(QI.Typo.chip)
                        if hasBody { DisclosureChevron(open: open) }
                    }
                    .foregroundStyle(QI.textMuted)
                    .padding(.horizontal, JC.z(8))
                    .frame(height: JC.z(20))
                    .background(Capsule().fill(QI.panel))
                    .overlay(Capsule().strokeBorder(QI.separator, lineWidth: 1))
                }
                .buttonStyle(.plain)
                Rectangle().fill(QI.separator).frame(height: QI.Metric.hairline)
            }
            if open, let body = turn.event?.body, !body.isEmpty {
                Text(verbatim: body)
                    .font(QI.Typo.secondary)
                    .foregroundStyle(QI.textMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(JC.z(10))
                    .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
            }
        }
        .padding(.vertical, JC.z(4))
    }

    private var commandRow: some View {
        let hasBody = turn.event?.body?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let open = actions.state.isOpen(turn.id)
        return VStack(alignment: .leading, spacing: JC.z(4)) {
            Button { if hasBody { actions.toggle(turn.id, row: turn.id) } } label: {
                HStack(alignment: .firstTextBaseline, spacing: JC.z(6)) {
                    Image(systemName: "terminal")
                        .font(JC.ui(QI.Typo.Size.code - 1))
                        .foregroundStyle(QI.textMuted)
                        .frame(width: JC.z(14))
                    Text(turn.text)
                        .font(QI.Typo.code)
                        .foregroundStyle(QI.textMuted)
                        .lineLimit(open ? 4 : 1)
                        .truncationMode(.tail)
                    if hasBody { DisclosureChevron(open: open) }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open, let body = turn.event?.body, !body.isEmpty {
                Text(verbatim: String(body.prefix(4000)))
                    .font(QI.Typo.code)
                    .foregroundStyle(QI.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(JC.z(8))
                    .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
                    .padding(.leading, JC.z(20))
            }
        }
    }

    private func calloutRow(isError: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: JC.z(8)) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "exclamationmark.circle")
                .font(QI.Typo.secondary)
                .foregroundStyle(isError ? QI.error : QI.attention)
            Text(verbatim: turn.text)
                .font(QI.Typo.secondary)
                .foregroundStyle(isError ? QI.errorText : QI.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, JC.z(10))
        .padding(.vertical, JC.z(7))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
            .strokeBorder((isError ? QI.error : QI.attention).opacity(0.35), lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pillRow(symbol: String) -> some View {
        HStack(spacing: JC.z(5)) {
            Image(systemName: symbol)
                .font(JC.ui(JC.Size.footnote))
                .foregroundStyle(QI.textMuted.opacity(0.8))
            Text(turn.text)
                .font(QI.Typo.chip)
                .foregroundStyle(QI.textMuted)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.vertical, JC.z(2))
    }

    private func expandableNoteRow(symbol: String) -> some View {
        let hasBody = turn.event?.body?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let open = actions.state.isOpen(turn.id)
        return VStack(alignment: .leading, spacing: JC.z(4)) {
            Button { if hasBody { actions.toggle(turn.id, row: turn.id) } } label: {
                HStack(alignment: .firstTextBaseline, spacing: JC.z(6)) {
                    Image(systemName: symbol)
                        .font(JC.ui(JC.Size.footnote))
                        .foregroundStyle(QI.textMuted)
                    Text(turn.text)
                        .font(QI.Typo.secondary)
                        .foregroundStyle(QI.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    if hasBody { DisclosureChevron(open: open) }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open, let body = turn.event?.body, !body.isEmpty {
                Text(verbatim: String(body.prefix(4000)))
                    .font(QI.Typo.secondary)
                    .foregroundStyle(QI.textMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(JC.z(8))
                    .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
                    .padding(.leading, JC.z(18))
            }
        }
    }

    private static func symbol(for style: ReadableEvent.Style) -> String {
        switch style {
        case .duration: return "clock"
        case .model: return "cpu"
        case .mode: return "shield"
        case .interrupt: return "stop.circle"
        case .hook: return "bolt"
        case .recap: return "text.quote"
        case .notification: return "bell"
        default: return "info.circle"
        }
    }

    /// Recognizes ACP plan update events (`[completed] Step 1\n[in_progress] Step 2`).
    nonisolated static func parseACPPlan(_ turn: ReadableTurn) -> [ReadableTodo]? {
        guard turn.kind == .event, turn.event == nil, turn.id.hasPrefix("acp-plan-") else { return nil }
        let lines = turn.text.split(separator: "\n", omittingEmptySubsequences: true)
        guard !lines.isEmpty else { return nil }
        var out: [ReadableTodo] = []
        for line in lines {
            if line.hasPrefix("[completed] ") {
                out.append(ReadableTodo(text: String(line.dropFirst(12)), status: .completed))
            } else if line.hasPrefix("[in_progress] ") {
                out.append(ReadableTodo(text: String(line.dropFirst(14)), status: .inProgress))
            } else if line.hasPrefix("[pending] ") {
                out.append(ReadableTodo(text: String(line.dropFirst(10)), status: .pending))
            } else {
                return nil
            }
        }
        return out.isEmpty ? nil : out
    }
}

/// Compact checklist card shared by TodoWrite/update_plan tool steps and ACP plan events.
struct ReaderTodoChecklistCard: View {
    let title: String
    let items: [ReadableTodo]

    private var doneCount: Int { items.count { $0.status == .completed } }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(6)) {
            HStack(spacing: JC.z(6)) {
                Image(systemName: "checklist")
                    .font(QI.Typo.secondary)
                    .foregroundStyle(QI.textMuted)
                Text(title)
                    .font(QI.Typo.rowStrong)
                    .foregroundStyle(QI.text)
                Text("\(doneCount)/\(items.count)")
                    .font(QI.Typo.chip)
                    .foregroundStyle(QI.textMuted)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: JC.z(4)) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: JC.z(7)) {
                        statusIcon(item.status)
                        Text(item.text)
                            .font(QI.Typo.row)
                            .foregroundStyle(item.status == .completed ? QI.textMuted : QI.text)
                            .strikethrough(item.status == .completed, color: QI.textMuted.opacity(0.6))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, JC.z(12))
        .padding(.vertical, JC.z(9))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func statusIcon(_ status: ReadableTodo.Status) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(QI.Typo.secondary)
                .foregroundStyle(QI.done)
        case .inProgress:
            Image(systemName: "circle.inset.filled")
                .font(QI.Typo.secondary)
                .foregroundStyle(QI.accent)
        case .pending:
            Image(systemName: "circle")
                .font(QI.Typo.secondary)
                .foregroundStyle(QI.textMuted.opacity(0.7))
        }
    }
}
