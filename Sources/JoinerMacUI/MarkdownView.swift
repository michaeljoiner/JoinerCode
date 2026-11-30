import SwiftUI

/// A small Markdown block renderer: headings, paragraphs, lists, fenced code, block quotes and rules.
/// Inline runs (bold, italic, code, links) go through AttributedString(markdown:).
enum MarkdownBlock: Identifiable, Equatable {
    case heading(Int, String)
    case paragraph(String)
    case list([ListItem])
    case code(String)
    case quote(String)
    case rule

    struct ListItem: Equatable {
        var depth: Int
        var marker: String
        var text: String
    }

    var id: String {
        switch self {
        case .heading(let l, let t): "h\(l):\(t)"
        case .paragraph(let t): "p:\(t)"
        case .list(let items): "l:" + items.map(\.text).joined(separator: "|")
        case .code(let t): "c:\(t)"
        case .quote(let t): "q:\(t)"
        case .rule: "rule"
        }
    }

    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var para: [String] = []
        var items: [ListItem] = []
        var quote: [String] = []
        var code: [String]?

        func flush() {
            if !para.isEmpty { blocks.append(.paragraph(para.joined(separator: " "))); para = [] }
            if !items.isEmpty { blocks.append(.list(items)); items = [] }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "))); quote = [] }
        }

        for raw in source.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "    ")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if code != nil {
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    blocks.append(.code((code ?? []).joined(separator: "\n"))); code = nil
                } else { code?.append(line) }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { flush(); code = []; continue }
            if trimmed.isEmpty { flush(); continue }
            if let h = heading(trimmed) { flush(); blocks.append(h); continue }
            if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" || $0 == "*" || $0 == "_" }), Set(trimmed).count == 1 {
                flush(); blocks.append(.rule); continue
            }
            if trimmed.hasPrefix(">") {
                if para.isEmpty == false || !items.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)); continue
            }
            if let item = listItem(line) {
                if !para.isEmpty || !quote.isEmpty { flush() }
                items.append(item); continue
            }
            // Continuation of a list item (indented) or of a paragraph.
            if !items.isEmpty, line.hasPrefix(" ") {
                items[items.count - 1].text += " " + trimmed; continue
            }
            if !items.isEmpty || !quote.isEmpty { flush() }
            para.append(trimmed)
        }
        if let code { blocks.append(.code(code.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    private static func heading(_ s: String) -> MarkdownBlock? {
        let hashes = s.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), s.dropFirst(hashes).first == " " else { return nil }
        return .heading(hashes, s.dropFirst(hashes).trimmingCharacters(in: .whitespaces))
    }

    private static func listItem(_ line: String) -> ListItem? {
        let indent = line.prefix { $0 == " " }.count
        let body = line.dropFirst(indent)
        let depth = min(3, indent / 2)
        if let first = body.first, "-*+".contains(first), body.dropFirst().first == " " {
            return ListItem(depth: depth, marker: depth % 2 == 0 ? "\u{2022}" : "\u{25E6}",
                            text: body.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        let digits = body.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3 {
            let rest = body.dropFirst(digits.count)
            if (rest.first == "." || rest.first == ")"), rest.dropFirst().first == " " {
                return ListItem(depth: depth, marker: digits + ".", text: rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }
}

struct MarkdownView: View {
    let source: String
    @State private var blocks: [MarkdownBlock] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(blocks) { block in
                view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .task(id: source) { blocks = MarkdownBlock.parse(source) }
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text, size: Self.headingSize(level), weight: .semibold))
                .padding(.top, level == 1 ? 4 : 12)
                .padding(.bottom, level == 1 ? 2 : 0)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            Text(Self.inline(text, size: 14.5)).lineSpacing(5)
        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.marker)
                            .font(JC.ui(JC.Size.reading)).foregroundStyle(JC.secondary)
                            .frame(minWidth: 16, alignment: .trailing)
                        Text(Self.inline(item.text, size: 14.5)).lineSpacing(4)
                    }
                    .padding(.leading, CGFloat(item.depth) * 20)
                }
            }
        case .code(let text):
            Text(text)
                .font(JC.mono(JC.Size.bodySmall)).lineSpacing(3)
                .foregroundStyle(JC.termText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
        case .quote(let text):
            HStack(spacing: 12) {
                Capsule().fill(Color.white.opacity(0.22)).frame(width: 3)
                Text(Self.inline(text, size: 14.5)).lineSpacing(5).foregroundStyle(JC.secondaryStrong)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Capsule().fill(Color.white.opacity(0.1)).frame(height: 2).padding(.vertical, 6)
        }
    }

    private static func headingSize(_ level: Int) -> CGFloat {
        switch level { case 1: 26; case 2: 20; case 3: 16.5; default: 14.5 }
    }

    static func inline(_ text: String, size: CGFloat, weight: Font.Weight = .regular) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var out = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        for run in out.runs {
            let range = run.range
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                out[range].font = JC.mono(size - 1.5)
                out[range].foregroundColor = JC.amberCode
                out[range].backgroundColor = Color.white.opacity(0.08)
            } else {
                var font = Font.system(size: size, weight: intent.contains(.stronglyEmphasized) ? .semibold : weight)
                if intent.contains(.emphasized) { font = font.italic() }
                out[range].font = font
            }
            if run.link != nil { out[range].foregroundColor = JC.blueText }
        }
        return out
    }
}
