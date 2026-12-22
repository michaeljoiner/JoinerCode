import SwiftUI
import JoinerProtocol
import JoinerCore

// The Inbox as a queue: what stops an agent first, then what can wait. One item is open, the rest are one
// line each, and an answered one shrinks to a grey line that says what happened.

enum InboxQueue {
    enum Section: CaseIterable, Sendable {
        case stopped, later
        var title: String { self == .stopped ? "Stopped until you answer" : "When you have a minute" }
    }

    /// The dot: an agent is stopped, something failed or can't be undone, or nothing is waiting on it.
    enum Tone: Sendable { case stopped, bad, idea }

    /// An item you answered here, kept where it stood until you leave the page.
    struct Answered: Identifiable, Equatable {
        var id: String
        var section: Section
        /// The row above it when it was answered; nil when it was the first of its section.
        var after: String?
        var title: String
        var outcome: String
    }

    enum Row: Identifiable, Equatable {
        case open(OverviewNeed), answered(Answered)
        var id: String { switch self { case .open(let n): n.id; case .answered(let a): a.id } }
    }

    /// A section's rows. An answered item shows as answered only once the daemon has cleared it, so an answer
    /// that didn't get through leaves the item as it was.
    static func rows(_ section: Section, needs: [OverviewNeed], answered: [Answered]) -> [Row] {
        var rows = needs.filter { $0.section == section }.map(Row.open)
        let waiting = Set(needs.map(\.id))
        for a in answered where a.section == section && !waiting.contains(a.id) {
            let i = a.after.flatMap { id in rows.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
            rows.insert(.answered(a), at: i)
        }
        return rows
    }

    /// The items in the order they are shown.
    static func ordered(_ needs: [OverviewNeed]) -> [OverviewNeed] {
        Section.allCases.flatMap { s in needs.filter { $0.section == s } }
    }
}

extension OverviewNeed {
    /// An agent can't go on until this is answered.
    var stopsAgent: Bool {
        guard case .attention(let a, _, _) = self else { return false }
        return switch a.kind {
        case .question, .permission, .error: true
        case .idle, .limit, .resources: false
        }
    }
    var section: InboxQueue.Section { stopsAgent ? .stopped : .later }
}

/// One line of the queue, open or closed.
struct InboxQueueRow: View {
    let item: InboxItem
    let open: Bool
    let canSend: Bool
    let focus: NeedCardFocus
    let toggle: () -> Void
    let answered: (String) -> Void
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(QI.Metric.space2)) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: JC.z(10)) {
                    InboxDot(tone: item.tone)
                    Text(item.spec.title).font(open ? QI.Typo.rowStrong : QI.Typo.row).foregroundStyle(QI.text)
                        .lineLimit(open ? 4 : 1).truncationMode(.tail).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: open)
                    Spacer(minLength: JC.z(8))
                    Text(item.source).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: JC.z(220), alignment: .trailing).fixedSize(horizontal: true, vertical: false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.header.project)
            .accessibilityLabel("\(item.spec.title), \(item.header.project), \(item.source)")
            .accessibilityHint(open ? "Closes it" : "Opens it")
            if open {
                InboxCard(item: item, canSend: canSend, focus: focus, answered: answered)
                    .padding(.leading, JC.z(18))
            }
        }
        .padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(open ? 12 : 8))
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
            .fill(open ? QI.panel : hover ? QI.hover : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
            .strokeBorder(open ? QI.separator : Color.clear, lineWidth: 1))
        .onHover { hover = $0 }
    }
}

struct InboxAnsweredRow: View {
    let row: InboxQueue.Answered

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: JC.z(10)) {
            Image(systemName: "checkmark").font(JC.ui(8, weight: .bold)).frame(width: JC.z(8)).accessibilityHidden(true)
            Text(row.title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: JC.z(8))
            Text(row.outcome).lineLimit(1).truncationMode(.middle).frame(maxWidth: JC.z(300), alignment: .trailing)
        }
        .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
        .padding(.horizontal, JC.z(12)).padding(.vertical, JC.z(6))
        .accessibilityElement(children: .combine)
    }
}

struct InboxDot: View {
    let tone: InboxQueue.Tone

    var body: some View {
        Group {
            switch tone {
            case .stopped: Circle().fill(QI.attention)
            case .bad: Circle().fill(QI.error)
            case .idea: Circle().strokeBorder(QI.textMuted, lineWidth: 1.2)
            }
        }
        .frame(width: JC.z(8), height: JC.z(8))
        .accessibilityHidden(true)
    }
}
