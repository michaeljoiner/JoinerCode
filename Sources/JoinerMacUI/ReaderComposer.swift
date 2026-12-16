import SwiftUI
import AppKit
import UniformTypeIdentifiers
import JoinerProtocol
import JoinerCore
import JoinerVoice

/// Unsent text per agent, so switching away and back keeps what was typed. In memory only: nothing is
/// written per keystroke (audit R12).
@MainActor
enum ReaderDrafts {
    private static var drafts: [SessionID: String] = [:]
    static func get(_ id: SessionID) -> String? { drafts[id] }
    static func set(_ id: SessionID, _ text: String) {
        // A paste of a megabyte isn't worth keeping.
        drafts[id] = text.isEmpty ? nil : String(text.prefix(20_000))
    }
}

/// The Reader's message box (5.3.7). Return sends, Shift-Return starts a new line, "/" opens the
/// harness's commands, "@" the project's files. Pictures and files come in by drop, paste or "+" and go
/// to the agent as paths; the mic dictates into the box. While the agent works, Return queues and
/// Cmd- or Ctrl-Return steers into the turn (when the driver can steer), and Esc or the stop button ends the turn
/// without ending the agent. The model and permission chips show while the box has focus or the pointer.
/// It takes the keyboard when `AppModel.composerFocusTick` changes; Tab from an empty box moves it to
/// the agent's card.
struct ReaderComposer: View {
    @Environment(AppModel.self) private var model
    let session: Session

    struct Attachment: Identifiable, Hashable {
        let id = UUID()
        var path: String
        var isImage: Bool
    }

    @State private var draft = ""
    @State private var attachments: [Attachment] = []
    @State private var error: String?
    @State private var dropping = false
    @State private var pasteMonitor: Any?
    @FocusState private var focused: Bool
    @State private var voice = VoiceInput()
    @State private var editing: (id: String, text: String)?
    @State private var commands: [ReaderSlashCommand] = []
    @State private var selection = 0
    @State private var paletteDismissed = false
    @State private var fileIndex: ReaderFileIndex?
    @State private var fileMatches: [String] = []
    @State private var fileSearch = 0
    @State private var mentionDismissed = false
    @State private var chosen: ReaderSlashCommand?
    /// A terminal-only command running beside the chat (`ReaderCommandPanel`).
    @State private var commandRun: ReaderCommandRun?
    /// The last error is a command that needs the agent's own terminal: offer to open it.
    @State private var offerTerminal = false

    private var caps: SessionDriverCapabilities? { model.has(DaemonFeature.chatDriversV2) ? session.driverCapabilities : nil }
    private var working: Bool { session.state == .working }
    private var canSend: Bool {
        chosen != nil || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }
    private var indexRoot: String { session.worktree?.path ?? session.cwd }

    private var placeholder: String {
        guard let c = chosen else { return voice.isActive ? "Listening" : "Message the agent" }
        return c.takesArguments ? c.summary : "Return to run"
    }

    /// Steering is offered: the driver can, the agent is working, and no permission card holds Cmd-Return.
    private var canSteer: Bool {
        working && caps?.steer == true && model.attention(for: session.id)?.kind != .permission
    }

    /// No key hints in the box: Return (send or queue) and Cmd-Return (steer) are the send button's tooltip.
    static func keyHints(working: Bool, canSteer: Bool) -> [String] { [] }

    private var commandQuery: String? {
        guard chosen == nil, !paletteDismissed, draft.hasPrefix("/"), !draft.contains(" "), !draft.contains("\n") else { return nil }
        return String(draft.dropFirst())
    }

    private var suggestions: [ReaderSlashCommand] {
        guard let q = commandQuery else { return [] }
        return Array(ReaderCommandCatalog.filter(commands, query: q).prefix(40))
    }

    private var lastWord: Substring {
        guard let i = draft.lastIndex(where: { $0 == " " || $0 == "\n" || $0 == "\t" }) else { return draft[...] }
        return draft[draft.index(after: i)...]
    }

    private var mentionQuery: String? {
        let w = lastWord
        guard !mentionDismissed, commandQuery == nil, w.hasPrefix("@"), !w.dropFirst().contains("@"),
              !w.dropFirst().hasPrefix("\"") else { return nil }
        return String(w.dropFirst())
    }

    private var fileSuggestions: [String] { mentionQuery == nil ? [] : fileMatches }
    private var paletteCount: Int { suggestions.isEmpty ? fileSuggestions.count : suggestions.count }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(8)) {
            if let shown = error {
                HStack(spacing: JC.z(10)) {
                    Label(shown, systemImage: "exclamationmark.triangle").font(QI.Typo.secondary).foregroundStyle(QI.errorText)
                    if offerTerminal {
                        Button("Open in Terminal") { error = nil; offerTerminal = false; model.openInTerminal(session) }
                            .buttonStyle(NeedCardButtonStyle(filled: false))
                    }
                }
                .padding(.horizontal, JC.z(4))
            }
            if !suggestions.isEmpty {
                ReaderCommandPalette(commands: suggestions, selection: min(selection, suggestions.count - 1),
                                     note: { chatRoute($0.name).paletteNote }) { complete($0) }
            } else if !fileSuggestions.isEmpty {
                ReaderFilePalette(paths: fileSuggestions, selection: min(selection, fileSuggestions.count - 1)) { completeFile($0) }
            }
            queuedChips
            VStack(alignment: .leading, spacing: JC.z(QI.Metric.space2)) {
                if !attachments.isEmpty { attachmentRow }
                HStack(alignment: .firstTextBaseline, spacing: JC.z(6)) {
                    if let c = chosen { commandToken(c) }
                    field
                }
                if voice.isActive, !voice.text.isEmpty {
                    Text(voice.text).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(2)
                }
                bar
            }
            .padding(.horizontal, JC.z(QI.Metric.space3)).padding(.top, JC.z(10)).padding(.bottom, JC.z(QI.Metric.space2))
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusComposer, style: .continuous).fill(QI.panel))
            .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusComposer, style: .continuous)
                .strokeBorder(dropping ? QI.accent : QI.separator, lineWidth: dropping ? 2 : 1))
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in receive(providers); return true }
        }
        .animation(.snappy(duration: 0.15), value: suggestions.isEmpty)
        .animation(.snappy(duration: 0.15), value: fileSuggestions.isEmpty)
        .task(id: session.id) { await loadCommands() }
        .sheet(item: $commandRun) { run in ReaderCommandPanel(run: run) { commandRun = nil } }
        .onAppear {
            installPasteMonitor(); attachIndex()
            // A chat agent coming on screen gets the keyboard (`focusAgentInput` may have run before this view existed).
            if model.selectedProjectSession?.id == session.id { DispatchQueue.main.async { focused = true } }
            if draft.isEmpty, let saved = ReaderDrafts.get(session.id) { draft = saved }
            if let p = ReaderComposerBridge.shared.prefill[session.id] { draft = p; ReaderComposerBridge.shared.prefill[session.id] = nil; focused = true }
        }
        .onChange(of: model.composerFocusTick) { _, _ in focused = true }
        .onChange(of: TerminalDictation.shared.composerRequest) { _, r in if r?.sessionID == session.id { toggleDictation() } }
        .onDisappear {
            if voice.isActive { voice.cancel() }
            if let m = pasteMonitor { NSEvent.removeMonitor(m); pasteMonitor = nil }
            detachIndex()
            ReaderDrafts.set(session.id, draft)
        }
        .onChange(of: ReaderComposerBridge.shared.prefill[session.id]) { _, p in
            guard let p else { return }
            draft = p; ReaderComposerBridge.shared.prefill[session.id] = nil; focused = true
        }
        .onChange(of: indexRoot) { _, _ in detachIndex(); attachIndex() }
    }

    // MARK: Field

    private var field: some View {
        TextField(placeholder, text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .font(QI.Typo.readerBody)
            .lineLimit(1...12)
            .focused($focused)
            .padding(.vertical, JC.z(5))
            .onKeyPress(.return, phases: .down) { press in
                if Self.composingText { return .ignored }
                if press.modifiers.contains(.shift) || press.modifiers.contains(.option) {
                    if !NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil) { draft += "\n" }
                    return .handled
                }
                if press.modifiers.contains(.command) || press.modifiers.contains(.control) {
                    // Cmd- or Ctrl-Return sends now, into the running turn, instead of queueing after it.
                    // A permission card's own Cmd-Return never gets here.
                    guard canSteer else { return .ignored }
                    send(steer: true); return .handled
                }
                let list = suggestions
                if !list.isEmpty {
                    let c = list[min(selection, list.count - 1)]
                    if c.takesArguments || draft != "/" + c.name { complete(c); return .handled }
                }
                let files = fileSuggestions
                if !files.isEmpty { completeFile(files[min(selection, files.count - 1)]); return .handled }
                send(); return .handled
            }
            .onKeyPress(.tab, phases: .down) { _ in
                let list = suggestions
                if !list.isEmpty { complete(list[min(selection, list.count - 1)]); return .handled }
                let files = fileSuggestions
                if !files.isEmpty { completeFile(files[min(selection, files.count - 1)]); return .handled }
                // From an empty box, Tab goes to the agent's card, where 1 to 9 answer it.
                guard draft.isEmpty, chosen == nil,
                      ReaderComposerBridge.shared.focusCard(session.id, hasCard: model.attention(for: session.id) != nil)
                else { return .ignored }
                return .handled
            }
            .onKeyPress(.upArrow, phases: .down) { _ in
                guard paletteCount > 0 else { return .ignored }
                selection = max(0, min(selection, paletteCount - 1) - 1); return .handled
            }
            .onKeyPress(.downArrow, phases: .down) { _ in
                guard paletteCount > 0 else { return .ignored }
                selection = min(paletteCount - 1, selection + 1); return .handled
            }
            .onKeyPress(.delete, phases: .down) { _ in
                guard draft.isEmpty, let c = chosen else { return .ignored }
                unchoose(c); return .handled
            }
            .onKeyPress(.escape, phases: .down) { _ in
                if !suggestions.isEmpty { paletteDismissed = true; return .handled }
                if !fileSuggestions.isEmpty { mentionDismissed = true; return .handled }
                guard working else { return .ignored }
                interrupt(); return .handled
            }
            .onChange(of: draft) { old, new in
                if !new.hasPrefix("/") { paletteDismissed = false }
                if !lastWord.hasPrefix("@") { mentionDismissed = false }
                if old != new { selection = 0 }
                adoptTypedCommand(new)
            }
            .onChange(of: mentionQuery) { _, q in
                if q != nil { fileIndex?.ensureStarted() }
                searchFiles()
            }
            .onChange(of: fileIndex?.version) { _, _ in searchFiles() }
    }

    // MARK: Bar: attach, dictate, chips, key hints, stop, send

    private var bar: some View {
        HStack(spacing: JC.z(QI.Metric.space2)) {
            Button(action: pickFiles) { barIcon("plus") }
                .buttonStyle(.plain).help("Attach images or files")
            Button(action: toggleDictation) { barIcon(voice.isActive ? "mic.fill" : "mic", active: voice.isActive) }
                .buttonStyle(.plain).help(voice.isActive ? "Stop dictating and put the words in the box" : "Dictate")
            chips
            Spacer(minLength: JC.z(QI.Metric.space2))
            ForEach(Self.keyHints(working: working, canSteer: canSteer), id: \.self) { h in
                Text(h).font(QI.Typo.code).foregroundStyle(QI.textMuted).lineLimit(1).fixedSize()
            }
            if working && caps?.interrupt != false {
                Button(action: interrupt) {
                    Image(systemName: "stop.fill").font(QI.Typo.secondary).foregroundStyle(QI.text)
                        .frame(width: JC.z(QI.Metric.buttonHeight), height: JC.z(QI.Metric.buttonHeight))
                        .background(Circle().fill(QI.control))
                }
                .buttonStyle(.plain).help("Stop this turn (Esc). The agent keeps running.")
            }
            Button { send() } label: {
                Image(systemName: "arrow.up").font(QI.Typo.button)
                    .foregroundStyle(canSend ? QI.onAccent : QI.textMuted)
                    .frame(width: JC.z(QI.Metric.buttonHeight), height: JC.z(QI.Metric.buttonHeight))
                    .background(Circle().fill(canSend ? QI.accent : QI.control))
            }
            .buttonStyle(.plain).disabled(!canSend)
            .help(working ? (canSteer ? "Queue for after this turn (Return). Ctrl+Return or Cmd+Return sends it now." : "Queue for after this turn (Return)") : "Send (Return)")
        }
    }

    private func barIcon(_ name: String, active: Bool = false) -> some View {
        Image(systemName: name).font(QI.Typo.row).foregroundStyle(active ? QI.accent : QI.textMuted)
            .frame(width: JC.z(QI.Metric.buttonHeight), height: JC.z(QI.Metric.buttonHeight)).contentShape(Rectangle())
    }

    /// Separate Model and Effort pickers, plus permission mode when non-default. Works across all harnesses.
    @ViewBuilder
    private var chips: some View {
        let harness = model.harness(session.harnessID)
        let live = model.store.live(session.id)
        let models = harness?.models ?? []
        let levels = harness?.effortLevels ?? []
        let currentModelID = session.model ?? live.metrics?.model
        let currentEffort = session.effort ?? live.metrics?.effort
        if !models.isEmpty {
            Menu {
                Button {
                    model.setModel(of: session, model: nil, effort: session.effort)
                } label: {
                    if session.model == nil { Label("Default", systemImage: "checkmark") } else { Text("Default") }
                }
                Divider()
                ForEach(models) { m in
                    Button {
                        model.setModel(of: session, model: m.id, effort: session.effort)
                    } label: {
                        if session.model == m.id { Label(m.label, systemImage: "checkmark") } else { Text(m.label) }
                    }
                }
            } label: {
                pickerChip(Self.modelLabel(model: currentModelID, models: models))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Model")
        }
        if !levels.isEmpty {
            Menu {
                Button {
                    model.setModel(of: session, model: session.model, effort: nil)
                } label: {
                    if session.effort == nil { Label("Default", systemImage: "checkmark") } else { Text("Default") }
                }
                Divider()
                ForEach(levels, id: \.self) { e in
                    Button {
                        model.setModel(of: session, model: session.model, effort: e)
                    } label: {
                        if session.effort == e { Label(e.capitalized, systemImage: "checkmark") } else { Text(e.capitalized) }
                    }
                }
            } label: {
                pickerChip(Self.effortLabel(effort: currentEffort))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Effort")
        }
        if let modes = caps?.permissionModes, !modes.isEmpty, model.has(DaemonFeature.permissionModes),
           let current = session.permissionMode, current != "default" {
            Menu {
                ForEach(modes, id: \.self) { m in
                    Button { model.send(.setPermissionMode(sessionID: session.id, mode: m)) } label: {
                        if m == current { Label(Self.modeName(m), systemImage: "checkmark") } else { Text(Self.modeName(m)) }
                    }
                }
            } label: {
                pickerChip(Self.modeName(current))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Permissions")
        }
    }

    private func pickerChip(_ text: String) -> some View {
        HStack(spacing: JC.z(3)) {
            Text(text).font(QI.Typo.chip).foregroundStyle(QI.textMuted).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(JC.ui(JC.Size.glyphSmall, weight: .semibold))
                .foregroundStyle(QI.textMuted.opacity(0.7))
        }
        .padding(.horizontal, JC.z(QI.Metric.space2)).frame(height: JC.z(21))
        .background(Capsule().fill(QI.control))
    }

    /// "opus · high", "opus", "Model".
    static func modelChip(model: String?, effort: String?) -> String {
        let parts = [model?.lowercased(), effort?.lowercased()].compactMap { $0 }
        return parts.isEmpty ? "Model" : parts.joined(separator: " \u{00B7} ")
    }

    /// Label for the standalone Model picker chip ("Opus 5.5", "Model").
    nonisolated static func modelLabel(model: String?, models: [ModelChoice] = []) -> String {
        guard let model, !model.isEmpty else { return "Model" }
        if let match = models.first(where: { $0.id == model }) { return match.label }
        return ModelName.display(model)
    }

    /// Label for the standalone Effort picker chip ("High", "Effort").
    nonisolated static func effortLabel(effort: String?) -> String {
        guard let effort, !effort.isEmpty else { return "Effort" }
        return effort.capitalized
    }

    private func toggleDictation() {
        if voice.isActive {
            guard voice.phase != .finishing else { return }
            Task {
                let text = await voice.finish()
                if !text.isEmpty { draft = VoiceText.append(text, to: draft) }
                focused = true
            }
        } else {
            voice.reset()
            Task { await voice.start() }
        }
    }

    /// "acceptEdits" reads as "Accept edits".
    static func modeName(_ raw: String) -> String {
        var out = ""
        for ch in raw {
            if ch.isUppercase, !out.isEmpty { out += " " + ch.lowercased() } else if ch == "_" || ch == "-" { out += " " } else { out.append(ch) }
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }

    // MARK: Queue chips

    @ViewBuilder
    private var queuedChips: some View {
        if let queued = session.queuedMessages, !queued.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(queued) { q in
                    HStack(spacing: 8) {
                        Image(systemName: q.mode == .steer ? "arrow.turn.down.right" : "clock").font(JC.ui(JC.Size.caption))
                            .foregroundStyle(JC.secondary)
                        if editing?.id == q.id {
                            TextField("Message", text: Binding(get: { editing?.text ?? "" }, set: { editing?.text = $0 }))
                                .textFieldStyle(.plain).font(JC.ui(JC.Size.small))
                                .onSubmit { saveEdit(q.id) }
                            Button("Save") { saveEdit(q.id) }.buttonStyle(RectButtonStyle(kind: .outline, height: 22))
                            Button("Cancel") { editing = nil }.buttonStyle(RectButtonStyle(kind: .quiet, height: 22))
                        } else {
                            Text(q.text).font(JC.ui(JC.Size.small)).lineLimit(1).truncationMode(.tail)
                            Text(q.mode == .steer ? "steer" : "queued").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                            Spacer(minLength: 0)
                            if q.mode != .steer, canSteer {
                                Button { sendNow(q) } label: { Image(systemName: "arrow.up").font(JC.ui(JC.Size.caption)) }
                                    .buttonStyle(.plain).help("Send now, into the running turn")
                            }
                            Button { editing = (q.id, q.text) } label: { Image(systemName: "pencil").font(JC.ui(JC.Size.caption)) }
                                .buttonStyle(.plain).help("Edit")
                            Button { model.send(.editQueuedMessage(sessionID: session.id, messageID: q.id, text: nil)) } label: {
                                Image(systemName: "xmark").font(JC.ui(JC.Size.caption))
                            }
                            .buttonStyle(.plain).help("Cancel this message")
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.card))
                }
            }
        }
    }

    /// A held message jumps the queue: taken off it and steered into the running turn.
    private func sendNow(_ q: QueuedUserMessage) {
        model.send(.editQueuedMessage(sessionID: session.id, messageID: q.id, text: nil))
        model.send(.messageWithMode(sessionID: session.id, text: q.text, mode: .steer))
    }

    private func saveEdit(_ id: String) {
        guard let e = editing, e.id == id else { return }
        let t = e.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Empty text cancels, as an edit to nothing means nothing to send.
        model.send(.editQueuedMessage(sessionID: session.id, messageID: id, text: t.isEmpty ? nil : t))
        editing = nil
    }

    // MARK: Sending

    private func send(steer: Bool = false) {
        let body = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = chosen.map { "/" + $0.name + (body.isEmpty ? "" : " " + body) } ?? body
        guard !text.isEmpty || !attachments.isEmpty else { return }
        if attachments.isEmpty, runOutsideTheChat(text) { return }
        let message = ([text] + attachments.map(\.path).map(Self.escaped)).filter { !$0.isEmpty }.joined(separator: " ")
        draft = ""; attachments = []; error = nil; chosen = nil
        ReaderDrafts.set(session.id, "")
        deliver(message, steer: steer)
    }

    /// Where a slash command goes in a chat session (a terminal session's own screen runs them all).
    private func chatRoute(_ name: String, arguments: String = "") -> ReaderChatRoute {
        guard session.chatMode == true else { return .agent }
        return ReaderChatRoute.route(name, arguments: arguments, harnessID: session.harnessID)
    }

    /// Handles a command that print mode can't run: true when it did (the message box is cleared).
    private func runOutsideTheChat(_ text: String) -> Bool {
        guard text.hasPrefix("/") else { return false }
        let rest = text.dropFirst()
        let gap = rest.firstIndex(where: { $0 == " " || $0 == "\n" }) ?? rest.endIndex
        let name = String(rest[..<gap]), args = String(rest[gap...])
        let route = chatRoute(name, arguments: args)
        guard route != .agent else { return false }
        func done() { draft = ""; chosen = nil; ReaderDrafts.set(session.id, "") }
        offerTerminal = false
        switch route {
        case .agent:
            return false
        case .panel(let arguments):
            if model.isRemote {
                error = "/\(name) runs in Claude's own terminal on the computer the agent runs on. Use Open in Terminal there."
                offerTerminal = true
                return true
            }
            let account = session.accountID.flatMap { id in model.store.accounts.first { $0.id == id } }
            error = nil
            commandRun = ReaderCommandRun(title: "/" + name, arguments: arguments, configDir: account?.configDir,
                                          accountLabel: account?.label, cwd: indexRoot)
        case .agentTerminal:
            error = "/\(name) works on this conversation in Claude's own terminal, not in chat."
            offerTerminal = true
        case .pickers:
            error = "Choose the model, effort and speed with the menus under the message box."
        }
        done()
        return true
    }

    /// A busy session on a v2 daemon is queued, or steered when asked and the driver can; anything else
    /// goes the plain way, as before.
    private func deliver(_ message: String, steer: Bool = false) {
        if working, caps != nil {
            let m: MessageMode = steer && caps?.steer == true ? .steer : .queue
            model.send(.messageWithMode(sessionID: session.id, text: message, mode: m))
        } else {
            model.send(.message(sessionID: session.id, text: message))
        }
    }

    private func interrupt() {
        if caps?.interrupt == true {
            model.send(.interruptSession(id: session.id))
        } else {
            // Older daemon: Esc, which the harness reads as an interrupt.
            model.send(.sendInput(sessionID: session.id, text: "\u{1B}"))
        }
    }

    private static var composingText: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    // MARK: Commands and files

    private func complete(_ c: ReaderSlashCommand) {
        chosen = c; draft = ""; selection = 0; focused = true
    }

    private func adoptTypedCommand(_ text: String) {
        guard chosen == nil, text.hasPrefix("/"), let gap = text.firstIndex(where: { $0 == " " || $0 == "\n" }) else { return }
        let name = text[text.index(after: text.startIndex)..<gap]
        guard let c = commands.first(where: { $0.name == name }) else { return }
        chosen = c
        draft = String(text[text.index(after: gap)...])
    }

    private func unchoose(_ c: ReaderSlashCommand) { chosen = nil; draft = "/" + c.name }

    private func commandToken(_ c: ReaderSlashCommand) -> some View {
        Text("/" + c.name).font(QI.Typo.rowStrong).foregroundStyle(QI.accent)
            .padding(.horizontal, JC.z(7)).padding(.vertical, JC.z(2))
            .background(RoundedRectangle(cornerRadius: QI.Metric.radiusRow, style: .continuous).fill(QI.control))
            .fixedSize()
            .onTapGesture { unchoose(c); focused = true }
            .help(c.summary + ". Backspace or click to edit.")
    }

    private func completeFile(_ path: String) {
        guard let at = draft.lastIndex(of: "@") else { return }
        let mention = path.contains(" ") ? "@\"\(path)\"" : "@" + path
        draft = String(draft[..<at]) + mention + " "
        selection = 0; fileMatches = []; focused = true
    }

    /// Searches the in-memory index off the main actor; a newer keystroke's search wins.
    private func searchFiles() {
        guard let q = mentionQuery, let core = fileIndex?.core else { fileMatches = []; return }
        fileSearch += 1
        let ticket = fileSearch
        Task {
            let found = await Task.detached(priority: .userInitiated) { core.search(q, limit: 40) }.value
            if ticket == fileSearch { fileMatches = found }
        }
    }

    private func attachIndex() {
        guard fileIndex == nil else { return }
        fileIndex = ReaderFileIndexes.acquire(indexRoot)
    }

    private func detachIndex() {
        guard let index = fileIndex else { return }
        fileIndex = nil; fileMatches = []
        ReaderFileIndexes.release(index.root)
    }

    private func loadCommands() async {
        let config = session.accountID.flatMap { id in model.store.accounts.first { $0.id == id }?.configDir }
        commands = await ReaderCommandCatalog.cached(harnessID: session.harnessID, configDir: config, cwd: indexRoot)
    }

    // MARK: Attachments

    private var attachmentRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: JC.z(8)) {
                ForEach(attachments) { a in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if a.isImage, let img = NSImage(contentsOfFile: a.path) {
                                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                                    .frame(width: JC.z(64), height: JC.z(64))
                                    .clipShape(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous))
                            } else {
                                HStack(spacing: JC.z(6)) {
                                    Image(systemName: "doc").font(JC.ui(JC.Size.small))
                                    Text((a.path as NSString).lastPathComponent).font(JC.ui(JC.Size.small)).lineLimit(1)
                                }
                                .padding(.horizontal, JC.z(10)).frame(height: JC.z(40))
                                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
                            }
                        }
                        Button { attachments.removeAll { $0.id == a.id } } label: {
                            Image(systemName: "xmark.circle.fill").font(JC.ui(JC.Size.large)).symbolRenderingMode(.palette)
                                .foregroundStyle(QI.text, QI.panel)
                        }
                        .buttonStyle(.plain).offset(x: 5, y: -5).help("Remove")
                    }
                }
            }
            .padding(.top, JC.z(5)).padding(.trailing, JC.z(6))
        }
        .scrollIndicators(.never)
    }

    static func escaped(_ path: String) -> String {
        var out = ""
        for ch in path {
            if " ()[]{}<>\"'`!#$&;|*?\\\t".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: indexRoot)
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { add(url.path) }
        focused = true
    }

    private func add(_ path: String) {
        guard !attachments.contains(where: { $0.path == path }) else { return }
        let isImage = UTType(filenameExtension: (path as NSString).pathExtension)?.conforms(to: .image) ?? false
        attachments.append(Attachment(path: path, isImage: isImage))
    }

    private func receive(_ providers: [NSItemProvider]) {
        for p in providers {
            if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in
                        if Self.isTransient(url), let data = try? Data(contentsOf: url), let saved = Self.saveImage(data) { add(saved) }
                        else { add(url.path) }
                    }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                p.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in if let saved = Self.saveImage(data) { add(saved) } }
                }
            }
        }
    }

    nonisolated static func isTransient(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return path.contains("/TemporaryItems/") || path.contains("/NSIRD_")
    }

    /// Picture data goes to `AttachmentFolder.url` (shared with `--add-dir` on Claude and Antigravity
    /// and matched by `ReadableAttachments.isAttachment` across all harnesses).
    nonisolated static func saveImage(_ data: Data) -> String? {
        guard let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let dir = AttachmentFolder.url
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "pasted-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6)).png")
        return (try? png.write(to: url)) != nil ? url.path : nil
    }

    /// Command-V with a picture on the pasteboard attaches it; text pastes as usual.
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v" else { return event }
            let took = MainActor.assumeIsolated { () -> Bool in
                guard focused else { return false }
                let pb = NSPasteboard.general
                let picture = pb.data(forType: .png) ?? pb.data(forType: .tiff)
                let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                if !urls.isEmpty, !(urls.count == 1 && picture != nil && Self.isTransient(urls[0])) {
                    for u in urls { add(u.path) }
                    return true
                }
                if let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return false }
                guard let picture, let path = Self.saveImage(picture) else { return false }
                add(path)
                return true
            }
            return took ? nil : event
        }
    }
}

/// Project files matching what is typed after "@", above the message box.
struct ReaderFilePalette: View {
    let paths: [String]
    let selection: Int
    let pick: (String) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(paths.enumerated()), id: \.element) { i, p in
                        Button { pick(p) } label: {
                            HStack(spacing: JC.z(10)) {
                                Image(systemName: "doc").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                                Text((p as NSString).lastPathComponent).font(JC.mono(JC.Size.bodySmall, weight: .medium))
                                    .foregroundStyle(QI.text).lineLimit(1)
                                Text((p as NSString).deletingLastPathComponent).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                                    .lineLimit(1).truncationMode(.head)
                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, JC.z(10)).frame(height: JC.z(28))
                            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(i == selection ? JC.Fill.selected : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(p)
                    }
                }
                .padding(JC.z(5))
            }
            .frame(maxHeight: min(CGFloat(paths.count) * 29 + 10, 250))
            .onChange(of: selection) { _, new in if paths.indices.contains(new) { proxy.scrollTo(paths[new]) } }
        }
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
    }
}

/// Slash commands matching what is typed after "/", above the message box.
struct ReaderCommandPalette: View {
    let commands: [ReaderSlashCommand]
    let selection: Int
    /// A note on the right for a command that doesn't go to the agent ("Opens a terminal").
    var note: (ReaderSlashCommand) -> String? = { _ in nil }
    let pick: (ReaderSlashCommand) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(commands.enumerated()), id: \.element.id) { i, c in
                        Button { pick(c) } label: {
                            HStack(spacing: JC.z(10)) {
                                Text("/" + c.name).font(JC.mono(JC.Size.bodySmall, weight: .medium)).foregroundStyle(QI.text).lineLimit(1)
                                Text(c.summary).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).lineLimit(1)
                                Spacer(minLength: 8)
                                if let n = note(c) { Text(n).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary) }
                                else if c.source != .builtIn { Text(c.source.rawValue).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary) }
                            }
                            .padding(.horizontal, JC.z(10)).frame(height: JC.z(28))
                            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(i == selection ? JC.Fill.selected : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(c.id)
                    }
                }
                .padding(JC.z(5))
            }
            .frame(maxHeight: min(CGFloat(commands.count) * 29 + 10, 250))
            .onChange(of: selection) { _, new in if commands.indices.contains(new) { proxy.scrollTo(commands[new].id) } }
        }
        .background(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).fill(QI.panel))
        .overlay(RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous).strokeBorder(QI.separator, lineWidth: 1))
    }
}
