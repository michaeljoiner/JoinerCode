import SwiftUI
import AppKit
import JoinerProtocol
import JoinerCore

// The one card for something that waits on you. Inbox, the
// Reader's attention slot and the terminal's docked bar all show it. What a card offers is worked out
// as plain values (`NeedCardSpec`), so tests can read it; `NeedCard` draws it and runs its keys.

/// Where a card is shown. The Reader and the terminal bar sit on the agent already, so they don't
/// offer "Open agent".
enum NeedCardPlacement: Sendable { case overview, reader, terminal }

enum NeedCardKind: Equatable, Sendable { case question, permission, plan, proposal, failure, notice, idle, terminalOnly }

/// What a card's button does. The card runs the ones marked "the card" itself; the host runs the rest.
enum NeedCardAction: Hashable, Sendable {
    /// Answers the item with this option.
    case answer(optionID: String)
    /// Sends typed text as the answer.
    case sendText(String)
    /// Keeps planning, with what should change.
    case planFeedback(String)
    case openAgent
    case openCoordinator
    /// Opens a proposal's details.
    case details
    case copy(String)
    case dismiss
    /// Approves (true) or dismisses (false) a proposal.
    case resolve(approve: Bool)
    case logIn(AccountID?)
    /// Switches the failed agent to this model and tries again.
    case setModelAndRetry(String)
    case answerInTerminal
    /// Opens a proposal in its editor.
    case edit
    /// Hands the keyboard back to the composer.
    case focusComposer
    /// Puts a reply in the composer.
    case prefill(String)
    // The card's own:
    /// Opens the card's reply field.
    case reply
    /// Opens the plan feedback field.
    case keepPlanning
    /// Picks or unpicks an option of a multiple choice question.
    case toggle(optionID: String)
    /// Sends the picked options.
    case submit
    /// Opens the model list.
    case changeModel

    /// Handled inside the card, never handed to the host.
    var isLocal: Bool {
        switch self {
        case .reply, .keepPlanning, .toggle, .submit, .changeModel: true
        default: false
        }
    }
}

struct NeedCardButton: Hashable, Sendable {
    var title: String
    var action: NeedCardAction
    /// The key that runs it from anywhere ("⌘↩"), shown on the button.
    var hint: String?

    init(_ title: String, _ action: NeedCardAction, hint: String? = nil) {
        self.title = title; self.action = action; self.hint = hint
    }
}

/// A numbered option row. Every row is a button; its number answers it while the card has focus.
struct NeedCardOption: Hashable, Sendable, Identifiable {
    /// 1-based.
    var number: Int
    var label: String
    var optionID: String
    var id: String { optionID }
}

/// Everything a card shows and offers, from the item's data.
struct NeedCardSpec: Equatable, Sendable {
    var kind: NeedCardKind
    var title: String
    var options: [NeedCardOption] = []
    var multiSelect = false
    /// The reply field takes text.
    var acceptsText = false
    /// The one filled button.
    var primary: NeedCardButton?
    /// The quiet button next to it.
    var secondary: NeedCardButton?
    /// Opens everything the card cuts short, next to the answers.
    var details: NeedCardButton?
    /// "Always allow <the exact rule>". Only when the daemon can name the rule; otherwise it's in the menu.
    var always: NeedCardButton?
    /// What the agent said right before asking.
    var reason: String?
    /// Deny is the main button and the button that allows is outlined in red.
    var destructive = false
    /// The "..." menu.
    var overflow: [NeedCardButton] = []
    /// For "Change model": the models to offer.
    var models: [ModelChoice] = []

    /// Choices short enough to be the buttons themselves; longer ones are listed as rows.
    var optionsAreButtons: Bool {
        !multiSelect && !options.isEmpty && options.count <= 4 && options.allSatisfy { $0.label.count <= 26 }
            && options.reduce(0) { $0 + $1.label.count } <= 64
    }

    /// Filled buttons on the card: one when it has a primary, never more.
    var filledButtons: Int { primary == nil ? 0 : 1 }
}

// MARK: Building specs

extension NeedCardSpec {
    /// The card for an attention item.
    static func attention(_ a: Attention, dismissable: Bool, placement: NeedCardPlacement,
                          models: [ModelChoice] = []) -> NeedCardSpec {
        var spec = attentionCard(a, dismissable: dismissable, placement: placement, models: models)
        // The Inbox shortens what an item is about; the agent's own screen shows it whole.
        if placement == .overview, !a.isTerminalOnly, isCutShort(a) { spec.details = NeedCardButton("Details", .details) }
        return spec
    }

    private static func isCutShort(_ a: Attention) -> Bool {
        if let plan = a.planMarkdown, !plan.isEmpty { return true }
        func long(_ s: String?) -> Bool { s.map { $0.count > 180 || $0.contains("\n") } ?? false }
        switch AttentionSummary(a).body {
        case .command(let c): return long(c)
        case .file(_, let diff): return !diff.isEmpty
        case .text: return long(a.failure?.detail ?? a.detail)
        }
    }

    private static func attentionCard(_ a: Attention, dismissable: Bool, placement: NeedCardPlacement,
                                      models: [ModelChoice]) -> NeedCardSpec {
        let open: [NeedCardButton] = placement == .overview ? [NeedCardButton("Open agent", .openAgent)] : []
        let dismiss: [NeedCardButton] = dismissable ? [NeedCardButton("Dismiss", .dismiss)] : []

        if let f = a.failure { return failure(a, f, placement: placement, dismissable: dismissable, models: models) }

        if a.isTerminalOnly {
            let primary = placement == .terminal ? NeedCardButton("Answer in the terminal", .answerInTerminal)
                : placement == .overview ? NeedCardButton("Open agent", .openAgent) : nil
            return NeedCardSpec(kind: .terminalOnly, title: "Waiting on a prompt in the terminal", primary: primary,
                                overflow: dismiss)
        }

        if let plan = a.planMarkdown, !plan.isEmpty {
            let approve = a.allowOption ?? a.options.first { $0.isPrimary }
            return NeedCardSpec(kind: .plan, title: "The agent has a plan",
                                primary: approve.map { NeedCardButton("Approve", .answer(optionID: $0.id), hint: "⌘↩") },
                                secondary: NeedCardButton("Keep planning", .keepPlanning), overflow: open)
        }

        if a.kind == .permission, a.responseMode == .message || a.responseMode == .notResumable {
            // The control channel is gone (the daemon restarted): the reply goes as a chat message.
            return NeedCardSpec(kind: .permission, title: "This request is from before a restart",
                                primary: NeedCardButton("Reply: go ahead", .prefill("Yes, go ahead.")),
                                secondary: NeedCardButton("Reply: don't", .prefill("No, don't do that.")),
                                overflow: open + dismiss)
        }

        if a.kind == .permission, let allow = a.allowOption, let deny = a.denyOption {
            let s = AttentionSummary(a)
            let trust = a.isTrustPrompt
            let allowButton = NeedCardButton(trust ? allow.label : "Allow", .answer(optionID: allow.id), hint: "⌘↩")
            let denyButton = NeedCardButton(trust ? deny.label : "Deny", .answer(optionID: deny.id), hint: "⌘.")
            // A risky request the daemon defaults to Deny keeps Deny as the filled button.
            let destructive = a.request?.destructive == true
            let denyFirst = destructive || AttentionCard.isMain(deny, in: a)
            var overflow: [NeedCardButton] = []
            var alwaysButton: NeedCardButton?
            if !destructive, let always = a.options.first(where: { $0.role == .allowAlways }), let rule = a.request?.alwaysRule {
                alwaysButton = NeedCardButton("Always allow \(rule)", .answer(optionID: always.id), hint: "⌥⌘↩")
            } else if let always = a.options.first(where: { $0.role == .allowAlways }) {
                let session = always.label.lowercased().contains("session")
                overflow.append(NeedCardButton(session ? "Allow for this session" : "Always allow", .answer(optionID: always.id), hint: "⌥⌘↩"))
            }
            // Words on an approval are a refusal with its reason.
            if a.acceptsText { overflow.append(NeedCardButton("Deny and say why", .reply)) }
            overflow += open
            let copy: String? = switch s.body {
            case .command(let c): c
            case .file(let path, _): path
            case .text: nil
            }
            if let copy { overflow.append(NeedCardButton(s.body.isCommand ? "Copy command" : "Copy path", .copy(copy))) }
            var spec = NeedCardSpec(kind: .permission, title: AttentionCard.headline(a, s),
                                    primary: denyFirst ? denyButton : allowButton, secondary: denyFirst ? allowButton : denyButton,
                                    overflow: overflow + dismiss)
            spec.always = alwaysButton
            spec.reason = a.request?.reason
            if destructive {
                spec.destructive = true
                spec.secondary = NeedCardButton("Allow anyway", .answer(optionID: allow.id))
            }
            return spec
        }

        let rows = a.options.filter { $0.id != "done" }.enumerated().map {
            NeedCardOption(number: $0.offset + 1, label: $0.element.label, optionID: $0.element.id)
        }
        let copyQuestion = NeedCardButton("Copy question", .copy([a.title, a.detail].compactMap { $0 }.joined(separator: "\n\n")))

        switch a.kind {
        case .question, .permission:
            // A permission with no clear Allow and Deny is shown as a choice, like a question.
            let title = a.kind == .permission ? AttentionCard.headline(a, AttentionSummary(a)) : a.title
            var spec = NeedCardSpec(kind: .question, title: title, options: rows, acceptsText: a.acceptsText)
            if a.request?.multiSelect == true, !rows.isEmpty {
                spec.multiSelect = true
                spec.primary = NeedCardButton("Submit", .submit)
            } else if rows.isEmpty, a.acceptsText {
                spec.primary = NeedCardButton("Reply", .reply)
            }
            if a.acceptsText, !rows.isEmpty { spec.secondary = NeedCardButton("Type a reply", .reply) }
            spec.overflow = open + [copyQuestion] + dismiss
            return spec
        case .idle:
            var spec = NeedCardSpec(kind: .idle, title: a.title, options: rows, acceptsText: a.acceptsText)
            spec.primary = a.acceptsText ? NeedCardButton("Reply", .reply)
                : placement == .overview ? NeedCardButton("Reply", .openAgent) : NeedCardButton("Reply", .focusComposer)
            spec.secondary = dismiss.first
            spec.overflow = placement == .overview && a.acceptsText ? open : []
            return spec
        case .error, .limit, .resources:
            var spec = NeedCardSpec(kind: .notice, title: a.title, options: rows, acceptsText: a.acceptsText)
            if let first = rows.first {
                spec.primary = NeedCardButton(first.label, .answer(optionID: first.optionID))
                spec.overflow = open
                spec.secondary = dismiss.first
            } else if placement == .overview {
                spec.primary = NeedCardButton("Open agent", .openAgent)
                spec.secondary = dismiss.first
            } else {
                spec.secondary = dismiss.first
            }
            return spec
        }
    }

    private static func failure(_ a: Attention, _ f: ChatFailure, placement: NeedCardPlacement, dismissable: Bool,
                                models: [ModelChoice]) -> NeedCardSpec {
        func option(_ id: String) -> AttentionOption? { a.options.first { $0.id == id } }
        let retry = option(ChatFailure.retryOption).map { NeedCardButton("Retry", .answer(optionID: $0.id)) }
        let terminal = option(ChatFailure.terminalOption).map { NeedCardButton("Open in Terminal", .answer(optionID: $0.id)) }
        let dismiss = option(ChatFailure.dismissOption).map { NeedCardButton("Dismiss", .answer(optionID: $0.id)) }
            ?? (dismissable ? NeedCardButton("Dismiss", .dismiss) : nil)
        var primary: NeedCardButton?
        switch f.kind {
        case ChatFailure.auth: primary = NeedCardButton("Log in", .logIn(f.accountID))
        case ChatFailure.model where !models.isEmpty && retry != nil: primary = NeedCardButton("Change model", .changeModel)
        default: primary = retry
        }
        if primary == nil, placement == .overview { primary = NeedCardButton("Open agent", .openAgent) }
        var overflow: [NeedCardButton] = []
        if let retry, primary != retry { overflow.append(retry) }
        let details = [a.title, f.detail ?? a.detail].compactMap { $0 }.joined(separator: "\n\n")
        overflow.append(NeedCardButton("Copy details", .copy(details)))
        if placement == .overview, primary?.action != .openAgent { overflow.append(NeedCardButton("Open agent", .openAgent)) }
        if let dismiss { overflow.append(dismiss) }
        return NeedCardSpec(kind: .failure, title: a.title, primary: primary, secondary: terminal, overflow: overflow,
                            models: models)
    }

    /// Agents a coordinator asked to start: "Start" or "Start 3".
    static func spawns(_ ps: [Proposal], hasAsker: Bool) -> NeedCardSpec {
        let names = ps.flatMap(\.spawn).map(\.title)
        let title = names.count == 1 ? "Start \u{201C}\(names[0])\u{201D}?" : "Start \(names.count) agents: " + names.joined(separator: ", ")
        return NeedCardSpec(kind: .proposal, title: title,
                            primary: NeedCardButton(names.count == 1 ? "Start" : "Start \(names.count)", .resolve(approve: true)),
                            secondary: NeedCardButton("Dismiss", .resolve(approve: false)),
                            details: NeedCardButton("Details", .details),
                            overflow: hasAsker ? [NeedCardButton("Open coordinator", .openCoordinator)] : [])
    }

    /// Any other proposal: an idea, a ship, an instruction edit, a notice.
    static func proposal(_ p: Proposal, hasAsker: Bool) -> NeedCardSpec {
        NeedCardSpec(kind: .proposal, title: p.title,
                     primary: NeedCardButton(p.kind.verb, .resolve(approve: true)),
                     secondary: NeedCardButton("Dismiss", .resolve(approve: false)),
                     details: p.kind == .notice && p.body.count < 180 ? nil : NeedCardButton("Details", .details),
                     overflow: hasAsker ? [NeedCardButton("Open coordinator", .openCoordinator)] : [])
    }

    /// An agent whose turn ended on a request for your go-ahead. Answered in the agent.
    static func waiting(message: String) -> NeedCardSpec {
        NeedCardSpec(kind: .idle, title: split(message).title, primary: NeedCardButton("Reply", .openAgent),
                     secondary: NeedCardButton("Dismiss", .dismiss), details: NeedCardButton("Details", .details))
    }

    /// A message's first line as a title, without Markdown marks, and what follows it.
    static func split(_ message: String) -> (title: String, rest: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let end = text.firstIndex(where: \.isNewline) ?? text.endIndex
        let title = text[..<end].drop { $0 == "#" || $0 == " " }.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
        return (title.isEmpty ? text : title, text[end...].trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// What a key does on this card while it has focus.
    func action(for key: NeedCardKeys.Key) -> NeedCardAction? {
        switch key {
        case .primary: return primary?.action
        case .option(let i):
            guard options.indices.contains(i) else { return nil }
            return multiSelect ? .toggle(optionID: options[i].optionID) : .answer(optionID: options[i].optionID)
        case .next, .leave: return nil
        }
    }
}

extension Proposal.Kind {
    /// The approve button's word.
    var verb: String {
        switch self {
        case .idea: "Approve"
        case .ship: "Ship"
        case .instructionEdit: "Apply"
        case .notice: "Got it"
        }
    }
}

private extension AttentionSummary.Body {
    var isCommand: Bool { if case .command = self { true } else { false } }
}

// MARK: Keys

/// Keys a card takes while it has keyboard focus: 1 to 9 answer with that option, Return runs the
/// primary, Tab moves to the next card and Esc gives the keyboard back. Never without focus, so digits
/// typed in the composer or the terminal stay text. The chords that work from anywhere are
/// `AttentionKeys`.
enum NeedCardKeys {
    enum Key: Equatable { case option(Int), primary, next, leave }

    static func key(characters: String, modifiers: EventModifiers, cardFocused: Bool) -> Key? {
        guard cardFocused, modifiers.subtracting([.capsLock, .numericPad]).isEmpty else { return nil }
        switch characters {
        case "\r", "\u{3}": return .primary
        case "\t": return .next
        case "\u{1b}": return .leave
        default:
            guard let n = Int(characters), (1...9).contains(n) else { return nil }
            return .option(n - 1)
        }
    }
}

/// A host's focus for its cards: which card has the keyboard, and where Tab goes.
struct NeedCardFocus {
    var binding: FocusState<String?>.Binding
    var id: String
    var next: () -> Void = {}
}

/// The top line of an Inbox card: the project, who asks, what kind of thing it is and how long ago.
struct NeedCardHeader: Equatable, Sendable {
    enum Tone: Sendable { case attention, accent, error, plain }
    var project: String
    var colorHex: String
    var rootPath: String?
    var who: String?
    var tag: String
    var tone: Tone = .plain
    var age = ""
}

struct NeedCardHeaderRow: View {
    let header: NeedCardHeader

    var body: some View {
        HStack(spacing: JC.z(QI.Metric.space2)) {
            ProjectTile(name: header.project, colorHex: header.colorHex, size: JC.z(QI.Metric.tile), radius: JC.z(QI.Metric.radiusTile),
                        rootPath: header.rootPath)
            HStack(spacing: JC.z(5)) {
                Text(header.project).foregroundStyle(QI.text).fontWeight(.medium)
                if let who = header.who { Text(who).foregroundStyle(QI.textMuted) }
            }
            .font(QI.Typo.secondary).lineLimit(1)
            Text(header.tag).font(QI.Typo.chip).foregroundStyle(ink).lineLimit(1)
                .padding(.horizontal, JC.z(7)).frame(height: JC.z(18))
                .background(Capsule().fill(fill))
                .fixedSize()
            Spacer(minLength: 0)
            Text(header.age).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private var ink: Color {
        switch header.tone {
        case .attention: QI.attentionText
        case .accent: QI.accent
        case .error: QI.errorText
        case .plain: QI.textMuted
        }
    }
    private var fill: Color {
        switch header.tone {
        case .attention: QI.attention.opacity(0.14)
        case .accent: QI.accent.opacity(0.14)
        case .error: QI.error.opacity(0.14)
        case .plain: QI.control
        }
    }
}

// MARK: The card

/// One card: context, title, the item's own content, numbered option rows, then one filled button, a
/// quiet one and "...". Panel background, a hairline border, radius 8, no shadow.
struct NeedCard<Content: View>: View {
    let spec: NeedCardSpec
    /// "tennis · Upload ASC localizations", in `secondary`.
    var context: String?
    /// The Inbox's richer top line, in place of `context`.
    var header: NeedCardHeader?
    /// More items from the same agent behind this one.
    var waiting = 0
    var placement: NeedCardPlacement = .overview
    /// Inside an open queue row, which already shows the title and draws the box.
    var embedded = false
    var enabled = true
    /// The host's focus. Without one the card keeps its own, and takes it when `focusTick` changes.
    var focus: NeedCardFocus?
    var focusTick = 0
    /// Folds the card away; its button shows when there is one.
    var collapse: (() -> Void)?
    let perform: (NeedCardAction) -> Void
    @ViewBuilder var content: Content

    @FocusState private var ownFocus: String?
    @State private var picked: Set<String> = []
    @State private var replying = false
    @State private var planning = false
    @State private var text = ""
    @State private var choosingModel = false
    @State private var hoverRow: String?
    @FocusState private var fieldFocused: Bool

    private static var ownID: String { "card" }

    private var isFocused: Bool {
        if let focus { return focus.binding.wrappedValue == focus.id }
        return ownFocus == Self.ownID
    }

    var body: some View {
        focusWiring(card)
            .focusEffectDisabled()
            .onKeyPress(phases: .down) { press in
                guard let key = NeedCardKeys.key(characters: press.characters, modifiers: press.modifiers, cardFocused: isFocused)
                else { return .ignored }
                switch key {
                case .next:
                    guard let focus else { return .ignored }
                    focus.next()
                    return .handled
                case .leave:
                    guard placement != .overview else { return .ignored }
                    ownFocus = nil
                    perform(.focusComposer)
                    return .handled
                case .primary, .option:
                    guard enabled, let action = spec.action(for: key) else { return .ignored }
                    run(action)
                    return .handled
                }
            }
            .onChange(of: focusTick) { _, _ in if focus == nil { ownFocus = Self.ownID } }
    }

    @ViewBuilder
    private func focusWiring(_ v: some View) -> some View {
        if let focus {
            v.focusable().focused(focus.binding, equals: focus.id)
        } else {
            v.focusable().focused($ownFocus, equals: Self.ownID)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: JC.z(header == nil ? QI.Metric.space2 : 10)) {
            if let header {
                NeedCardHeaderRow(header: header)
            } else if context != nil || waiting > 0 {
                HStack(spacing: JC.z(QI.Metric.space2)) {
                    if let context { Text(context).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1) }
                    Spacer(minLength: 0)
                    if waiting > 0 { Text("\(waiting) more waiting").font(QI.Typo.secondary).foregroundStyle(QI.textMuted) }
                }
            }
            if !embedded { HStack(alignment: .firstTextBaseline, spacing: JC.z(QI.Metric.space2)) {
                if isNotice {
                    Image(systemName: "info.circle").font(QI.Typo.row).foregroundStyle(QI.textMuted).accessibilityHidden(true)
                }
                Text(spec.title).font(QI.Typo.rowStrong)
                    .foregroundStyle(spec.kind == .failure ? QI.errorText : QI.text)
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let collapse {
                    Spacer(minLength: 0)
                    Button(action: collapse) {
                        Image(systemName: "chevron.down").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                            .frame(width: JC.z(22), height: JC.z(18)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show the terminal under this card. The prompt stays open.")
                    .accessibilityLabel("Show terminal")
                }
            } }
            if let reason = spec.reason, reason != spec.title {
                Text(reason).font(QI.Typo.row).foregroundStyle(QI.textMuted)
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            content
            if showsOptionRows { optionRows }
            if replying || planning { field }
            buttons.disabled(!enabled)
        }
        .padding(.vertical, embedded ? 0 : JC.z(QI.Metric.cardPaddingVertical))
        .padding(.horizontal, embedded ? 0 : JC.z(QI.Metric.cardPaddingHorizontal))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(embedded ? Color.clear : isNotice ? QI.inset : QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous)
            .strokeBorder(embedded ? Color.clear : isFocused ? QI.accent.opacity(0.7) : QI.separator, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.title)
    }

    /// A notice tells; it doesn't ask: an info mark, an inset fill and a quiet button.
    private var isNotice: Bool { spec.kind == .notice }

    /// A notice's single choice is already its button; listing it as "1 Stop" too repeats it.
    private var showsOptionRows: Bool {
        guard !spec.options.isEmpty, !spec.optionsAreButtons || isNotice else { return false }
        if isNotice, spec.options.count == 1, spec.primary?.action == .answer(optionID: spec.options[0].optionID) { return false }
        return true
    }

    // MARK: Options

    private var optionRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(spec.options) { o in
                let on = picked.contains(o.optionID)
                Button { run(spec.multiSelect ? .toggle(optionID: o.optionID) : .answer(optionID: o.optionID)) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: JC.z(QI.Metric.space2)) {
                        Text("\(o.number)").font(QI.Typo.code).foregroundStyle(QI.textMuted)
                            .frame(minWidth: JC.z(18), minHeight: JC.z(18))
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(QI.control))
                        if spec.multiSelect {
                            Image(systemName: on ? "checkmark.square.fill" : "square").font(QI.Typo.row)
                                .foregroundStyle(on ? QI.accent : QI.textMuted)
                        }
                        Text(o.label).font(QI.Typo.row).foregroundStyle(QI.text)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, JC.z(6)).padding(.vertical, JC.z(3))
                    .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous)
                        .fill(hoverRow == o.optionID ? QI.hover : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .onHover { hoverRow = $0 ? o.optionID : (hoverRow == o.optionID ? nil : hoverRow) }
                .help(optionHelp(o))
            }
        }
    }

    private func optionHelp(_ o: NeedCardOption) -> String {
        guard o.number <= 9 else { return o.label }
        return placement == .overview ? "\(o.label) (press \(o.number))" : "\(o.label) (press \(o.number), or ⌥⌘\(o.number) from anywhere)"
    }

    // MARK: Field

    private var field: some View {
        HStack(spacing: JC.z(QI.Metric.space2)) {
            TextField(planning ? "What should change?" : spec.options.isEmpty ? "Type a reply" : "Or type your own",
                      text: $text, axis: .vertical)
                .textFieldStyle(.plain).font(QI.Typo.row).lineLimit(1...4)
                .focused($fieldFocused)
                .onSubmit(sendText)
                .onKeyPress(.escape) { replying = false; planning = false; return .handled }
                .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(6))
                .background(RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous).fill(QI.inset))
            Button("Send", action: sendText)
                .buttonStyle(NeedCardButtonStyle(filled: false))
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func sendText() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        perform(planning ? .planFeedback(t) : .sendText(t))
        text = ""; replying = false; planning = false
    }

    // MARK: Buttons

    private var buttons: some View {
        HStack(spacing: JC.z(QI.Metric.space2)) {
            if spec.optionsAreButtons, !isNotice {
                ForEach(spec.options) { o in
                    button(NeedCardButton(o.label, .answer(optionID: o.optionID), hint: "\(o.number)"), look: .quiet)
                }
            }
            if let p = spec.primary {
                button(p, look: isNotice ? .quiet : .filled)
                    .popover(isPresented: $choosingModel, arrowEdge: .bottom) { modelList }
            }
            // Details beside the answer; Dismiss is the quietest, so it never competes with either.
            if let d = spec.details { button(d, look: .quiet) }
            if let s = spec.secondary {
                button(s, look: spec.destructive ? .danger : s.action == .reply ? .plain : spec.details != nil && (s.action == .dismiss || s.action == .resolve(approve: false)) ? .plain : .quiet)
            }
            if let a = spec.always { button(a, look: .plain).truncationMode(.middle).layoutPriority(-1) }
            Spacer(minLength: 0)
            if !spec.overflow.isEmpty {
                Menu {
                    ForEach(spec.overflow, id: \.self) { b in
                        Button(b.hint.map { "\(b.title)  \($0)" } ?? b.title) { run(b.action) }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(QI.Typo.row).foregroundStyle(QI.textMuted)
                        .frame(width: JC.z(26), height: JC.z(QI.Metric.buttonHeight)).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More")
                .accessibilityLabel("More")
            }
        }
    }

    private func button(_ b: NeedCardButton, look: NeedCardButtonStyle.Look) -> some View {
        Button { run(b.action) } label: {
            HStack(spacing: JC.z(6)) {
                Text(b.title).lineLimit(1)
                if let hint = b.hint { Text(hint).font(QI.Typo.code).opacity(0.6) }
            }
        }
        .buttonStyle(NeedCardButtonStyle(look: look))
        .disabled(b.action == .submit && picked.isEmpty)
        .help(b.hint.map { "\(b.title) (\($0))" } ?? b.title)
    }

    private var modelList: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Try again with").font(QI.Typo.secondary).foregroundStyle(QI.textMuted).padding(.bottom, 4)
            ForEach(spec.models) { m in
                Button { choosingModel = false; perform(.setModelAndRetry(m.id)) } label: {
                    Text(m.label).font(QI.Typo.row).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).padding(.vertical, 3)
            }
        }
        .padding(JC.z(QI.Metric.space3)).frame(minWidth: JC.z(200), alignment: .leading)
    }

    private func run(_ action: NeedCardAction) {
        switch action {
        case .reply:
            replying = true; planning = false; fieldFocused = true
        case .keepPlanning:
            planning.toggle(); replying = false; fieldFocused = planning
        case .toggle(let id):
            if !picked.insert(id).inserted { picked.remove(id) }
        case .submit:
            // A multiple choice answer lists its labels with ", " (`ReadableQuestion.picked`).
            let labels = spec.options.filter { picked.contains($0.optionID) }.map(\.label)
            let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = (labels + (typed.isEmpty ? [] : [typed])).joined(separator: ", ")
            guard !answer.isEmpty else { return }
            perform(.sendText(answer))
        case .changeModel:
            choosingModel = true
        default:
            perform(action)
        }
    }
}

extension NeedCard where Content == EmptyView {
    init(spec: NeedCardSpec, context: String? = nil, waiting: Int = 0, placement: NeedCardPlacement = .overview,
         enabled: Bool = true, focus: NeedCardFocus? = nil, focusTick: Int = 0, perform: @escaping (NeedCardAction) -> Void) {
        self.init(spec: spec, context: context, waiting: waiting, placement: placement, enabled: enabled, focus: focus,
                  focusTick: focusTick, perform: perform) { EmptyView() }
    }
}

/// The card's button looks: the one filled answer in the text color, the quiet rest, plain text, and a red
/// outline for a button that allows something destructive. Color stays out of the buttons otherwise.
struct NeedCardButtonStyle: ButtonStyle {
    enum Look { case filled, quiet, plain, danger }
    var look: Look

    init(look: Look) { self.look = look }
    init(filled: Bool) { look = filled ? .filled : .quiet }

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous)
        return configuration.label
            .font(QI.Typo.button)
            .foregroundStyle(look == .filled ? QI.bg : look == .quiet ? QI.text : look == .danger ? QI.errorText : QI.textMuted)
            .padding(.horizontal, JC.z(QI.Metric.space3))
            .frame(height: JC.z(QI.Metric.buttonHeight))
            .background(shape.fill(look == .filled ? QI.text : look == .quiet ? QI.control : Color.clear))
            .overlay(shape.strokeBorder(look == .danger ? QI.error.opacity(0.6) : Color.clear, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(shape)
    }
}

// MARK: Running an attention card's actions

extension AppModel {
    /// Runs what a card's button asked for, for an attention item.
    func perform(_ action: NeedCardAction, on a: Attention) {
        switch action {
        case .answer(let id):
            if let o = a.options.first(where: { $0.id == id }) { answer(a, option: o) }
        case .sendText(let t):
            answer(a, text: t)
        case .planFeedback(let t):
            answer(a, option: a.denyOption, text: t)
        case .openAgent:
            if let s = store.session(a.sessionID) { pick(s) }
        case .copy(let t):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(t, forType: .string)
        case .dismiss:
            dismiss(a)
        case .logIn(let id):
            let accountID = id ?? store.session(a.sessionID)?.accountID
            if let account = store.accounts.first(where: { $0.id == accountID }) { login(account: account) }
            else if let s = store.session(a.sessionID) { pick(s) }
        case .setModelAndRetry(let m):
            guard let s = store.session(a.sessionID) else { return }
            var commands: [Command] = [.setSessionModel(id: s.id, model: m, effort: s.effort)]
            if let retry = a.options.first(where: { $0.id == ChatFailure.retryOption }) {
                commands.append(.answer(attentionID: a.id, version: a.version, optionID: retry.id, text: nil))
            }
            send(sequence: commands)
        case .answerInTerminal:
            dismiss(a)
            openTerminal(a.sessionID)
        case .focusComposer:
            focusAgentInput()
        case .prefill(let t):
            ReaderComposerBridge.shared.prefill[a.sessionID] = t
        case .resolve, .openCoordinator, .details, .edit, .reply, .keepPlanning, .toggle, .submit, .changeModel:
            break
        }
    }
}

// MARK: The item's own content

/// What an attention item is about, under the card's title: the command, the file with a diff preview,
/// the question's detail, or why a session failed.
struct NeedCardAttentionBody: View {
    let attention: Attention
    /// Overview keeps it short; the agent's own screen shows more.
    var compact = false

    var body: some View {
        let s = AttentionSummary(attention)
        VStack(alignment: .leading, spacing: JC.z(6)) {
            if let f = attention.failure {
                if let d = f.detail ?? attention.detail, !d.isEmpty {
                    Text(d).font(QI.Typo.code).foregroundStyle(QI.textMuted)
                        .lineLimit(compact ? 2 : 6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            } else if let plan = attention.planMarkdown, !plan.isEmpty {
                if compact {
                    Text(plan).font(QI.Typo.row).foregroundStyle(QI.textMuted).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                } else {
                    ReaderPlanBody(plan: plan)
                }
            } else if attention.isTerminalOnly {
                Text(attention.detail ?? AttentionCard.terminalNote).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                    .lineLimit(4).fixedSize(horizontal: false, vertical: true)
            } else if attention.kind == .permission, attention.planMarkdown == nil {
                permission(s)
            } else if let d = attention.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty, d != attention.title {
                Text(d).font(QI.Typo.row).foregroundStyle(QI.textMuted)
                    .lineLimit(compact ? 3 : 8).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if let sub = s.subagent {
                Text("From \(sub)").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            }
            if let id = attention.pageID { ShowcaseAttentionButton(pageID: id, title: attention.pageTitle, sessionID: attention.sessionID) }
        }
    }

    @ViewBuilder
    private func permission(_ s: AttentionSummary) -> some View {
        switch s.body {
        case .command(let c):
            Text(c).font(QI.Typo.code).foregroundStyle(QI.text)
                .lineLimit(compact ? 2 : 6).truncationMode(.middle).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(7))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
        case .file(let path, let diff):
            VStack(alignment: .leading, spacing: 0) {
                Text(abbreviatedPath(path)).font(QI.Typo.code).foregroundStyle(QI.text)
                    .lineLimit(1).truncationMode(.head)
                    .padding(.horizontal, JC.z(10)).padding(.vertical, JC.z(7))
                if !diff.isEmpty, !compact { AttentionDiff(lines: diff) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.inset))
            .clipShape(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous))
        case .text(let t):
            if t != attention.title {
                Text(t).font(QI.Typo.row).foregroundStyle(QI.textMuted).lineLimit(compact ? 3 : 5)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        if let note = s.note, !note.isEmpty, !compact {
            Text(note).font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                .lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
}
