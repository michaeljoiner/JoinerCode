import SwiftUI
import JoinerProtocol
import JoinerCore

// The Inbox's queue as plain values: what is stopped and what can wait, which item is open, and the
// grey lines answered items leave behind.

/// One thing waiting on the owner, on one computer.
struct InboxEntry: Identifiable {
    enum Dot { case stopped, danger, quiet }

    var computer: Computer
    var item: NeedsYouOrder.Item

    var id: String { computer.id + "/" + item.id }

    /// An agent can't go on until this is answered: a question, a permission request or a failure.
    var isStopped: Bool {
        guard case .attention(let a) = item else { return false }
        return a.kind == .permission || a.kind == .question || a.kind == .error || a.failure != nil
    }

    var dot: Dot {
        guard case .attention(let a) = item, isStopped else { return .quiet }
        return a.kind == .error || a.failure != nil || a.request?.destructive == true ? .danger : .stopped
    }

    /// Everything waiting on every computer, as the page lists it: the stopped ones first, each part in the
    /// shared order.
    @MainActor static func all(_ computers: [Computer]) -> [InboxEntry] {
        let list = computers.flatMap { c in
            NeedsYouOrder.merged(attention: c.store.attention, proposals: c.openProposals).map { InboxEntry(computer: c, item: $0) }
        }
        let sorted = computers.count < 2 ? list : list.sorted {
            NeedsYouOrder.precedes(group: $0.item.group, createdAt: $0.item.createdAt, id: $0.id,
                                   group: $1.item.group, createdAt: $1.item.createdAt, id: $1.id)
        }
        return sorted.filter(\.isStopped) + sorted.filter { !$0.isStopped }
    }
}

/// An answer given here, as the grey line that takes the item's place.
struct InboxAnswer: Identifiable, Equatable {
    var id: String
    var title: String
    var outcome: String
    var stopped: Bool
    /// The row above it when it was answered. Nil: the top of its section.
    var after: String?
    /// The computer took the answer. Until then nothing is claimed.
    var confirmed = false
}

/// Which item is open and what was answered here. Lives as long as the Inbox shows.
@MainActor @Observable
final class InboxQueue {
    enum Row: Identifiable {
        case entry(InboxEntry), answer(InboxAnswer)
        var id: String { switch self { case .entry(let e): e.id; case .answer(let a): "done:" + a.id } }
        var entryID: String { switch self { case .entry(let e): e.id; case .answer(let a): a.id } }
    }

    /// The owner's pick. Nil: the first item. Empty: everything folded.
    private(set) var picked: String?
    /// True for a moment after the next item opened by itself, so a second tap can't answer it unread.
    private(set) var settling = false
    private var answers: [InboxAnswer] = []
    private var ids: [String] = []

    static let keptAnswers = 6

    func openID(in entries: [InboxEntry]) -> String? {
        if picked == "" { return nil }
        if let picked, entries.contains(where: { $0.id == picked }) { return picked }
        return entries.first?.id
    }

    func toggle(_ id: String, in entries: [InboxEntry]) { picked = openID(in: entries) == id ? "" : id }

    /// The list changed. When the open item went, the one after it opens.
    func listChanged(to new: [String]) {
        let old = ids
        ids = new
        let open = picked == "" ? nil : picked ?? old.first
        guard let open, let at = old.firstIndex(of: open), !new.contains(open) else {
            // Keeps what is open open when something is added above it.
            if picked == nil, let open, new.contains(open) { picked = open }
            return
        }
        picked = old[(at + 1)...].first { new.contains($0) }
        settling = true
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            settling = false
        }
    }

    func rows(_ entries: [InboxEntry], stopped: Bool) -> [Row] {
        let live = Set(entries.map(\.id))
        var rows = entries.filter { $0.isStopped == stopped }.map(Row.entry)
        for a in answers where a.confirmed && a.stopped == stopped && !live.contains(a.id) {
            let at = a.after.flatMap { x in rows.firstIndex { $0.entryID == x } }.map { $0 + 1 } ?? 0
            rows.insert(.answer(a), at: at)
        }
        return rows
    }

    /// What the cards call around an answer.
    func sink(for entry: InboxEntry, title: String, in entries: [InboxEntry]) -> AnswerSink {
        AnswerSink(begin: { [weak self] outcome in
            guard let self else { return }
            let section = self.rows(entries, stopped: entry.isStopped)
            let at = section.firstIndex { $0.entryID == entry.id } ?? 0
            self.answers.removeAll { $0.id == entry.id }
            self.answers.append(InboxAnswer(id: entry.id, title: title, outcome: outcome, stopped: entry.isStopped,
                                            after: at > 0 ? section[at - 1].entryID : nil))
        }, end: { [weak self] ok in
            guard let self, let i = self.answers.firstIndex(where: { $0.id == entry.id }) else { return }
            guard ok else { self.answers.remove(at: i); return }
            self.answers[i].confirmed = true
            if self.answers.count > Self.keptAnswers { self.answers.removeFirst(self.answers.count - Self.keptAnswers) }
            // A question that came back with its next part is still open: that wasn't its outcome.
            Task {
                try? await Task.sleep(for: .seconds(1))
                if self.ids.contains(entry.id) { self.answers.removeAll { $0.id == entry.id } }
            }
        })
    }

    func forgetAnswers() { answers.removeAll { $0.confirmed } }
}

/// Lets a card tell the Inbox what was answered. Absent on the agent's screen and on sheets.
struct AnswerSink {
    var begin: @MainActor (String) -> Void
    var end: @MainActor (Bool) -> Void
}

extension EnvironmentValues {
    @Entry var answerSink: AnswerSink?
}

// MARK: Rows

/// The line every item has: dot, title, "agent · age". Tap to open or fold it.
struct InboxRowHeader: View {
    var entry: InboxEntry
    var title: String
    var who: String
    var open: Bool
    var toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: QI.Metric.space3) {
                InboxDotView(dot: entry.dot).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                // Who asks goes under it: beside it, a phone has no room left for the request itself.
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(open ? QI.Typo.rowStrong : QI.Typo.row).foregroundStyle(QI.text)
                        .lineLimit(open ? nil : 2).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(who).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(state)\(title), \(who)")
        .accessibilityHint(open ? "Folds it" : "Opens it")
    }

    private var state: String {
        switch entry.dot { case .stopped: "Stopped. "; case .danger: "Stopped, needs care. "; case .quiet: "" }
    }
}

struct InboxDotView: View {
    var dot: InboxEntry.Dot

    var body: some View {
        switch dot {
        case .stopped: Circle().fill(QI.attention).frame(width: 8, height: 8)
        case .danger: Circle().fill(QI.error).frame(width: 8, height: 8)
        case .quiet: Circle().strokeBorder(QI.textMuted, lineWidth: 1.5).frame(width: 8, height: 8)
        }
    }
}

/// An answered item: one grey line with the outcome.
struct InboxAnswerRow: View {
    var answer: InboxAnswer

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: QI.Metric.space3) {
            Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold)).frame(width: 8)
            Text(answer.title).lineLimit(1)
            Spacer(minLength: QI.Metric.space2)
            Text(answer.outcome).lineLimit(1).frame(maxWidth: 170, alignment: .trailing)
        }
        .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
        .accessibilityElement(children: .combine)
    }
}
