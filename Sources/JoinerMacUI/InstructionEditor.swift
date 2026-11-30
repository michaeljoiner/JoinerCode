import SwiftUI
import AppKit
import JoinerProtocol

/// Roomy monospaced plain-text editor for instruction files.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        let tv = NSTextView()
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = .monospacedSystemFont(ofSize: JC.Size.bodyLarge, weight: .regular)
        tv.textColor = NSColor(white: 0.92, alpha: 1)
        tv.insertionPointColor = .white
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainerInset = NSSize(width: 28, height: 20)
        tv.delegate = context.coordinator
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 22; style.maximumLineHeight = 22
        tv.defaultParagraphStyle = style
        tv.typingAttributes[.paragraphStyle] = style
        scroll.documentView = tv
        context.coordinator.textView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = context.coordinator.textView else { return }
        tv.isEditable = isEditable
        if tv.string != text {
            context.coordinator.suppress = true
            tv.string = text
            context.coordinator.suppress = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        weak var textView: NSTextView?
        var suppress = false
        init(_ parent: CodeEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard !suppress, let tv = textView else { return }
            parent.text = tv.string
        }
    }
}

// MARK: History

/// Line diff for the history sheet, built on the standard library's `difference(from:)`.
enum LineDiff {
    struct Line: Hashable {
        enum Kind { case same, added, removed, gap }
        var kind: Kind
        var text: String
    }

    /// Lines going from `old` to `new`, unchanged runs cut to `context` lines around each change.
    static func lines(old: String, new: String, context: Int = 3) -> [Line] {
        let a = split(old), b = split(new)
        let diff = b.difference(from: a)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var all: [Line] = []
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) { all.append(Line(kind: .removed, text: a[i])); i += 1 }
            else if j < b.count, inserted.contains(j) { all.append(Line(kind: .added, text: b[j])); j += 1 }
            else if i < a.count, j < b.count { all.append(Line(kind: .same, text: a[i])); i += 1; j += 1 }
            else { break }
        }
        // Keep `context` unchanged lines on each side of a change; one gap marker per cut run.
        let changed = all.indices.filter { all[$0].kind != .same }
        guard !changed.isEmpty else { return [] }
        var keep = Set<Int>()
        for c in changed { for k in max(0, c - context)...min(all.count - 1, c + context) { keep.insert(k) } }
        var out: [Line] = []
        var skipped = 0
        for (k, line) in all.enumerated() {
            if keep.contains(k) {
                if skipped > 0 { out.append(Line(kind: .gap, text: "\(skipped) unchanged line\(skipped == 1 ? "" : "s")")); skipped = 0 }
                out.append(line)
            } else { skipped += 1 }
        }
        if skipped > 0 { out.append(Line(kind: .gap, text: "\(skipped) unchanged line\(skipped == 1 ? "" : "s")")) }
        return out
    }

    /// Added and removed line counts.
    static func counts(_ lines: [Line]) -> (added: Int, removed: Int) {
        (lines.filter { $0.kind == .added }.count, lines.filter { $0.kind == .removed }.count)
    }

    private static func split(_ s: String) -> [String] {
        s.isEmpty ? [] : s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }
}

/// Earlier versions of one instruction file (kept by the daemon each time JoinerCode replaced it), with
/// a diff against the file as it is now and Restore. Restoring is a normal save, so the current text
/// becomes a version too and the restore can be undone the same way.
struct InstructionHistorySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let project: Project
    let path: String
    /// The file's text on disk now.
    let current: String
    var onRestored: () -> Void

    @State private var versions: [InstructionVersion]?
    @State private var selected: String?
    @State private var error: String?
    @State private var restoring = false

    private var version: InstructionVersion? { versions?.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("History of \((path as NSString).lastPathComponent)").font(JC.ui(JC.Size.sheetTitle, weight: .semibold))
                    Text("Versions JoinerCode replaced when it saved this file.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                }
                Spacer()
                if let error { Text(error).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText).lineLimit(2).frame(maxWidth: 260) }
            }
            .padding(20)
            Divider().opacity(0.4)
            HStack(spacing: 0) {
                list.frame(width: 220)
                Divider().opacity(0.4)
                diffPane.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().opacity(0.4)
            HStack {
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(RectButtonStyle(kind: .plain))
                Button(restoring ? "Restoring" : "Restore this version") { Task { await restore() } }
                    .buttonStyle(RectButtonStyle(kind: .primary))
                    .disabled(version == nil || restoring || version?.content == current)
            }
            .padding(16)
        }
        .frame(width: 820, height: 560)
        .task { await load() }
    }

    @ViewBuilder
    private var list: some View {
        if let versions {
            if versions.isEmpty {
                Text("No earlier versions yet. Each save from the Instructions editor keeps the text it replaces.")
                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(versions) { v in
                            let on = v.id == selected
                            Button { selected = v.id } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(v.savedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(JC.ui(JC.Size.bodySmall, weight: on ? .semibold : .regular))
                                    Text(summary(v)).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(on ? JC.Fill.selected : Color.clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(8)
                }
            }
        } else {
            JCSpinner(size: 14).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var diffPane: some View {
        if let v = version {
            let lines = LineDiff.lines(old: current, new: v.content)
            VStack(alignment: .leading, spacing: 8) {
                Text(lines.isEmpty ? "This version matches the file as it is now."
                                   : "Restoring this version makes these changes to the file as it is now.")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    .padding(.horizontal, 16).padding(.top, 12)
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { _, l in row(l) }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 16)
                }
            }
        } else if versions?.isEmpty == false {
            Text("Pick a version on the left.").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func row(_ l: LineDiff.Line) -> some View {
        let (mark, color, fill): (String, Color, Color) = switch l.kind {
        case .added: ("+", JC.greenText, JC.green.opacity(0.10))
        case .removed: ("-", JC.redText, JC.red.opacity(0.10))
        case .same: (" ", JC.secondaryStrong, .clear)
        case .gap: ("⋯", JC.secondary, .clear)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(mark).frame(width: 10, alignment: .center)
            Text(l.text.isEmpty ? " " : l.text).fixedSize(horizontal: true, vertical: false)
        }
        .font(JC.mono(JC.Size.label)).foregroundStyle(color)
        .padding(.vertical, 1).padding(.trailing, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill)
    }

    private func summary(_ v: InstructionVersion) -> String {
        let c = LineDiff.counts(LineDiff.lines(old: v.content, new: current, context: 0))
        let lines = v.content.isEmpty ? 0 : v.content.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(lines) lines · now +\(c.added) -\(c.removed)"
    }

    private func load() async {
        if model.isDemo { versions = []; return }
        do {
            let list = try await model.store.request(.instructionHistory(projectID: project.id, path: path), as: [InstructionVersion].self)
            versions = list
            selected = list.first?.id
        } catch {
            versions = []
            self.error = error.localizedDescription
        }
    }

    private func restore() async {
        guard let v = version else { return }
        restoring = true; error = nil
        defer { restoring = false }
        do {
            _ = try await model.store.request(.writeInstructionFile(projectID: project.id, path: path, content: v.content))
            onRestored()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
