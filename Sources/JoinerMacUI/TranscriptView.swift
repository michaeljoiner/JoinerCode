import SwiftUI
import JoinerProtocol
import JoinerCore

/// A conversation read back, natively at 120 Hz via `ReaderTableView` (AppKit `NSTableView` +
/// TextKit 2 + `CommitLatticeMarkdown` + off-main `ReaderRenderer` actor), in a centered column at most
/// `readerMaxWidth` wide. Which steps show is the window's `AppModel.readerVisibility` ("..." > View >
/// Steps). Cmd+F (`AppModel.showReaderFind`) opens a find field at the top.
struct TranscriptView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    let feed: TranscriptFeed
    @State private var scrollMode: ReaderScrollMode = .followEnd
    /// What the rich rows call into. Nil for a past conversation, which has no live session behind it.
    @State private var actions: ReaderActions?
    @State private var finding = false
    @State private var find = ReaderFindState()
    /// Changes each time find moves, so the table scrolls even to the same row again.
    @State private var findTick = 0
    @FocusState private var findFocused: Bool

    /// The session whose daemon commands (images, full output) serve this feed.
    private var sessionID: SessionID? {
        switch feed.source {
        case .session(let id), .subagent(let id, _): id
        case .transcript: nil
        }
    }

    private var rows: [ReaderRow] {
        ReaderRow.build(from: feed.turns, visibility: model.readerVisibility)
    }

    var body: some View {
        let rows = rows
        VStack(spacing: 0) {
            if finding { findBar(rows) }
            if feed.hasEarlier {
                Button { Task { await feed.showEarlier(store: model.store) } } label: {
                    Text(feed.loadingEarlier ? "Loading earlier messages" : "Show earlier messages")
                        .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                }
                .buttonStyle(.plain)
                .disabled(feed.loadingEarlier)
                .padding(.vertical, JC.z(6))
            }

            ReaderTableView(rows: rows, scrollMode: $scrollMode, dark: colorScheme == .dark, actions: actions,
                            resetsAt: sessionID.flatMap { model.store.session($0)?.usageLimit?.until },
                            reveal: finding ? find.currentRowID.map { ($0, findTick) } : nil,
                            scale: UIScale.shared.factor)
                .overlay(alignment: .bottomTrailing) {
                    if scrollMode == .freeScrolling && !rows.isEmpty {
                        Button {
                            scrollMode = .followEnd
                        } label: {
                            HStack(spacing: JC.z(5)) {
                                Image(systemName: "arrow.down").font(JC.ui(QI.Typo.Size.chip, weight: .semibold))
                                Text("Jump to latest").font(QI.Typo.chip)
                            }
                            .foregroundStyle(QI.text)
                            .padding(.horizontal, JC.z(11))
                            .frame(height: JC.z(28))
                            .background(Capsule().fill(QI.panel))
                            .overlay(Capsule().strokeBorder(QI.separator, lineWidth: 1))
                            .shadow(color: .black.opacity(0.28), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(14)
                    }
                }
                .overlay { placeholder }
        }
        .onAppear {
            if actions == nil {
                let a = ReaderActions(model: model, feed: feed, sessionID: sessionID)
                a.ownedImages = ReadableAttachments.ownerImages(in: feed.turns)
                actions = a
            }
        }
        .onChange(of: feed.turns.count) { _, _ in
            actions?.ownedImages = ReadableAttachments.ownerImages(in: feed.turns)
        }
        .onChange(of: model.readerFindTick) { _, _ in
            finding = true
            findFocused = true
        }
        .onChange(of: rows.map(\.id)) { _, _ in
            guard finding else { return }
            find.update(rows: rows)
        }
    }

    // MARK: Find

    private func findBar(_ rows: [ReaderRow]) -> some View {
        HStack(spacing: JC.z(QI.Metric.space2)) {
            Image(systemName: "magnifyingglass").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            TextField("Find in the conversation", text: $find.query)
                .textFieldStyle(.plain).font(QI.Typo.row)
                .focused($findFocused)
                .onChange(of: find.query) { _, _ in find.update(rows: rows); findTick &+= 1 }
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { find.previous() } else { find.next() }
                    findTick &+= 1
                    return .handled
                }
                .onKeyPress(.escape) { closeFind(); return .handled }
            Text(find.label).font(QI.Typo.chip).foregroundStyle(QI.textMuted).lineLimit(1).fixedSize()
            Button { find.previous(); findTick &+= 1 } label: {
                Image(systemName: "chevron.up").font(QI.Typo.secondary).frame(width: JC.z(20), height: JC.z(20)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(QI.textMuted).help("Previous match (Shift-Return)").disabled(find.matches.isEmpty)
            Button { find.next(); findTick &+= 1 } label: {
                Image(systemName: "chevron.down").font(QI.Typo.secondary).frame(width: JC.z(20), height: JC.z(20)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(QI.textMuted).help("Next match (Return)").disabled(find.matches.isEmpty)
            Button(action: closeFind) {
                Image(systemName: "xmark").font(QI.Typo.secondary).frame(width: JC.z(20), height: JC.z(20)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(QI.textMuted).help("Close (Esc)")
        }
        .padding(.horizontal, JC.z(10)).frame(height: JC.z(QI.Metric.buttonHeight + 4))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
        .frame(maxWidth: JC.z(ReaderTableController.readerColumnWidth))
        .padding(.horizontal, JC.z(QI.Metric.space4)).padding(.top, JC.z(QI.Metric.space2)).padding(.bottom, JC.z(4))
        .frame(maxWidth: .infinity)
    }

    private func closeFind() {
        finding = false
        find.query = ""
        find.update(rows: [])
        model.focusAgentInput()
    }

    @ViewBuilder
    private var placeholder: some View {
        if feed.turns.isEmpty {
            Group {
                if let e = feed.loadError { Text("Could not load the conversation: \(e)").foregroundStyle(QI.errorText) }
                else if feed.available == false { Text(feed.reason ?? "This conversation can't be read here.") }
                else if feed.available == nil { Text("Loading") }
                else { Text("No messages yet.") }
            }
            .font(QI.Typo.row).foregroundStyle(QI.textMuted).multilineTextAlignment(.center)
            .padding(24)
        }
    }
}
