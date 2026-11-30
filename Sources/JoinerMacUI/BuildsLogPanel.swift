import SwiftUI
import AppKit
import JoinerProtocol

/// A remote job's log beside the Builds page: it follows the end while the job runs (unless scrolled
/// up), can be searched, copied, and run again.
struct RemoteJobLogPanel: View {
    let log: RemoteJobLog
    let row: RemoteJobRow?
    let cancelling: Bool
    let close: () -> Void
    let cancel: () -> Void
    let rerun: () -> Void

    @State private var query = ""
    @State private var searching = false
    @State private var current = 0
    @State private var copied = false
    @FocusState private var searchFocused: Bool

    var body: some View {
        let matches = searching ? LogSearch.matches(in: log.text, query: query) : []
        VStack(alignment: .leading, spacing: 0) {
            header
            if searching { searchBar(matches.count) }
            status
            ZStack {
                LogTextView(text: log.text, revision: log.revision, generation: log.generation,
                            matches: matches, current: matches.isEmpty ? nil : min(current, matches.count - 1))
                if log.loading && log.text.isEmpty {
                    VStack { SkeletonRows(rows: 6, height: 10) }.padding(JC.Space.l)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if log.text.isEmpty, log.error == nil {
                    Text(log.done ? "This job wrote no output." : "No output yet.")
                        .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                }
            }
            .background(JC.Fill.inset)
        }
        .background(Color(white: 0.085))
        .overlay(alignment: .leading) { Rectangle().fill(JC.Fill.hairline).frame(width: 1) }
        .background {
            // Keyboard: ⌘F searches, Escape closes search, then the log.
            Group {
                Button("") { searching = true; searchFocused = true }.keyboardShortcut("f", modifiers: .command)
                Button("") { if searching { searching = false; query = "" } else { close() } }.keyboardShortcut(.escape, modifiers: [])
            }
            .opacity(0).accessibilityHidden(true)
        }
        .onChange(of: query) { current = 0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Log")
    }

    private var job: RemoteJob? { row?.job }

    private var header: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            HStack(alignment: .top, spacing: JC.Space.s) {
                if let job { RemoteJobIcon(phase: job.phase).padding(.top, 2) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(job?.label ?? "Log").font(JC.mono(JC.Size.body, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if let row { Text(row.place).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1) }
                }
                Spacer(minLength: JC.Space.s)
                Button(action: close) {
                    Image(systemName: "xmark").font(JC.ui(JC.Size.caption, weight: .semibold)).foregroundStyle(JC.secondaryStrong)
                        .frame(width: JC.z(24), height: JC.z(22)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Close the log (Escape)").accessibilityLabel("Close the log")
            }
            HStack(spacing: JC.Space.s) {
                if let job {
                    BuildsChip(text: cancelling ? "Cancelling" : BuildsFormat.result(job), tint: job.phase.tint)
                    RemoteJobDuration(job: job).foregroundStyle(JC.secondary)
                }
                Spacer(minLength: JC.Space.s)
                Button { searching.toggle(); searchFocused = searching; if !searching { query = "" } } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(RectButtonStyle(kind: .outline, height: 24)).fixedSize().help("Search the log (⌘F)").accessibilityLabel("Search the log")
                Button(copied ? "Copied" : "Copy") {
                    copyToPasteboard(log.text)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                }
                .buttonStyle(RectButtonStyle(kind: .outline, height: 24)).fixedSize().disabled(log.text.isEmpty)
                .help("Copy the whole log")
                if let job, job.phase.isFinished {
                    Button("Run Again", action: rerun).buttonStyle(RectButtonStyle(kind: .outline, height: 24)).fixedSize()
                        .help("Run \(job.command) on \(job.host) again")
                } else if job != nil {
                    Button("Cancel", action: cancel).buttonStyle(RectButtonStyle(kind: .outline, height: 24)).fixedSize()
                        .foregroundStyle(JC.redText).disabled(cancelling)
                }
            }
        }
        .padding(EdgeInsets(top: JC.Space.m, leading: JC.Space.l, bottom: JC.Space.m, trailing: JC.Space.m))
    }

    private func searchBar(_ count: Int) -> some View {
        HStack(spacing: JC.Space.s) {
            Image(systemName: "magnifyingglass").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            TextField("Find in log", text: $query)
                .textFieldStyle(.plain).font(JC.ui(JC.Size.bodySmall))
                .focused($searchFocused)
                .onSubmit { if count > 0 { current = (current + 1) % count } }
                .accessibilityLabel("Find in log")
            if !query.isEmpty {
                Text(count == 0 ? "No matches" : "\(min(current, count - 1) + 1) of \(count)\(count >= LogSearch.maxMatches ? "+" : "")")
                    .font(JC.ui(JC.Size.label)).monospacedDigit().foregroundStyle(JC.secondary)
            }
            Button { if count > 0 { current = (current - 1 + count) % count } } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.plain).disabled(count == 0).help("Previous match").accessibilityLabel("Previous match")
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Button { if count > 0 { current = (current + 1) % count } } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.plain).disabled(count == 0).help("Next match").accessibilityLabel("Next match")
                .keyboardShortcut("g", modifiers: .command)
        }
        .padding(.horizontal, JC.Space.l).padding(.vertical, 6)
        .background(JC.Fill.card)
    }

    @ViewBuilder private var status: some View {
        let lines: [(String, Color)] = [
            log.error.map { ($0, JC.redText) },
            log.trimmed ? ("The start of this log was dropped to keep it fast. Copy has the rest.", JC.secondary) : nil,
            log.watching && !log.done ? ("Following new output", JC.blueText) : nil,
        ].compactMap { $0 }
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(lines, id: \.0) { l in Text(l.0).font(JC.ui(JC.Size.label)).foregroundStyle(l.1).fixedSize(horizontal: false, vertical: true) }
            }
            .padding(.horizontal, JC.Space.l).padding(.bottom, JC.Space.s)
        }
    }
}

// MARK: Text view

/// The log text in a read-only `NSTextView` (TextKit 1: a long log lays out lazily). New output is
/// appended, not reset; the view stays at the end while it was at the end. Error lines show red,
/// warnings amber, and search matches highlighted.
struct LogTextView: NSViewRepresentable {
    let text: String
    let revision: Int
    let generation: Int
    var matches: [NSRange] = []
    var current: Int?

    final class Coordinator {
        var generation = -1
        var length = 0
        var matches: [NSRange] = []
        var current: Int?
        var fontScale: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let tv = NSTextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 12, height: 10)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.layoutManager?.allowsNonContiguousLayout = true
        tv.setAccessibilityLabel("Log output")
        scroll.documentView = tv
        return scroll
    }

    private static func attributes() -> [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedSystemFont(ofSize: JC.Size.label * UIScale.shared.factor, weight: .regular),
         .foregroundColor: NSColor(JC.termText)]
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView, let storage = tv.textStorage else { return }
        let c = context.coordinator
        let ns = text as NSString
        let atEnd = scroll.documentVisibleRect.maxY >= tv.bounds.maxY - 24
        let scale = UIScale.shared.factor
        if c.generation != generation || ns.length < c.length || c.fontScale != scale {
            storage.setAttributedString(NSAttributedString(string: text, attributes: Self.attributes()))
            Self.tone(storage, from: 0)
            c.generation = generation
            c.length = ns.length
            c.fontScale = scale
            c.matches = []
            if atEnd || c.length == 0 { tv.scrollToEndOfDocument(nil) }
        } else if ns.length > c.length {
            let start = c.length
            storage.beginEditing()
            storage.append(NSAttributedString(string: ns.substring(from: start), attributes: Self.attributes()))
            Self.tone(storage, from: start)
            storage.endEditing()
            c.length = ns.length
            if atEnd { tv.scrollToEndOfDocument(nil) }
        }
        if c.matches != matches || c.current != current {
            highlight(tv, old: c.matches)
            c.matches = matches
            c.current = current
        }
    }

    private func highlight(_ tv: NSTextView, old: [NSRange]) {
        guard let lm = tv.layoutManager else { return }
        let length = (tv.string as NSString).length
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
        for (i, r) in matches.enumerated() where NSMaxRange(r) <= length {
            lm.addTemporaryAttribute(.backgroundColor, value: i == current ? NSColor(JC.amber).withAlphaComponent(0.55)
                                     : NSColor(JC.amber).withAlphaComponent(0.22), forCharacterRange: r)
        }
        if let current, matches.indices.contains(current), NSMaxRange(matches[current]) <= length {
            tv.scrollRangeToVisible(matches[current])
        }
    }

    /// Colors error and warning lines from the line holding `from` to the end.
    private static func tone(_ storage: NSTextStorage, from: Int) {
        let ns = storage.string as NSString
        guard from < ns.length else { return }
        var at = ns.lineRange(for: NSRange(location: from, length: 0)).location
        while at < ns.length {
            let line = ns.lineRange(for: NSRange(location: at, length: 0))
            switch LogSearch.tone(Substring(ns.substring(with: line))) {
            case .error: storage.addAttribute(.foregroundColor, value: NSColor(JC.redText), range: line)
            case .warning: storage.addAttribute(.foregroundColor, value: NSColor(JC.amberText), range: line)
            case .success: storage.addAttribute(.foregroundColor, value: NSColor(JC.greenText), range: line)
            case .plain: break
            }
            at = NSMaxRange(line)
            if line.length == 0 { break }
        }
    }
}
