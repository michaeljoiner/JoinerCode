import Foundation
import JoinerProtocol

// Cards that match the screen: the fallback for prompts no hook reports.
//
// After an agent's output settles, the daemon reads its screen (ScreenModel) and asks the harness's
// reader (ScreenPrompts.swift) what is on it:
//   - a menu and no card: raise one (Codex and the heuristic harnesses have no other source), unless
//     the person is at the keyboard using it;
//   - a menu and a card from a notification or OSC 7501: give the card the screen's real options and keys;
//   - a card and no menu: the prompt was answered somewhere else (the terminal), so the card goes.
// Every answer is checked against a fresh read before a key is typed: an answer for a question that
// is no longer showing is refused instead of landing in another prompt. After the keys the screen is
// read once more (`verifyScreenAnswer`): if the same menu is still there and nothing was drawn since,
// the keys were lost and are typed again, once. If that fails too the agent gets the "Waiting on a
// prompt in the terminal" card saying so. An answer never ends with the menu up and no card.
//
// Claude Code reports its approvals and questions through a hook the daemon holds open
// (PermissionHooks.swift). While one is held for a session nothing here raises or changes a card for
// it, and a session whose hooks report prompts gets `promptHookGrace` for the hook to arrive before a
// menu on screen is believed. What is left for Claude is the folder trust question (StatusTrust.swift)
// and prompts whose hook never came or was lost.

struct PromptSyncState {
    /// The card this sync raised or took over, and the prompt it shows.
    var card: AttentionID?
    var prompt: ScreenPrompt?
    /// When the screen first showed no menu while a card was open.
    var missSince: Date?
    var lastOutputAt = Date.distantPast
    var scheduled = false
    /// JoinerCode is typing an answer's keys until then; the redraws they cause are not a new prompt.
    var ownKeysUntil: Date?
    /// The "Waiting on a prompt in the terminal" card: a dialog's key hint is on screen but no reader
    /// could make out its choices. It goes when the hint does, or becomes a full card once one can.
    var waitCard: AttentionID?
    /// When a menu with no card was first seen, for sessions whose hooks report prompts.
    var menuSince: Date?
    /// An answer whose keys were typed, until the screen shows its menu gone.
    var pending: PendingScreenAnswer?
    /// The prompt whose answer could not be typed: its card stays "answer in the terminal" while it is up.
    var failedSignature: String?
    /// A read is already set for when the person's typing has been quiet long enough.
    var typingRecheck = false
}

/// An answer typed at a menu and not yet seen to land.
struct PendingScreenAnswer {
    var signature: String
    /// The option's place in the prompt, or nil for typed text.
    var option: Int?
    var text: String?
    var typedAt: Date
    var attempt = 1
}

extension Daemon {
    /// How long output must be quiet before the screen is read (lets a redraw finish).
    static let promptQuiet: TimeInterval = 0.3
    /// A card goes only after the menu has been gone this long.
    static let promptGoneAfter: TimeInterval = 1.2
    /// Menus seen this soon after keyboard input are the person's own (a /model picker, say).
    static let promptTypingQuiet: TimeInterval = 4
    /// How long a session whose hooks report prompts gets for the hook to arrive, before a prompt
    /// seen on the screen or in a status report gets a card of its own.
    static let promptHookGrace: TimeInterval = 1
    /// How long after an answer's last key the screen is read to see that its menu went. Long enough
    /// for a busy Mac to redraw: a second try typed into a menu that was only slow to go would land in
    /// whatever came next.
    static let promptVerifyAfter: TimeInterval = 1.5

    func promptSyncSoon(_ sid: SessionID) {
        promptSync[sid, default: PromptSyncState()].lastOutputAt = Date()
        guard promptSync[sid]?.scheduled != true else { return }
        promptSync[sid]?.scheduled = true
        queue.asyncAfter(deadline: .now() + Self.promptQuiet) { [weak self] in self?.promptSyncFire(sid) }
    }

    private func promptSyncFire(_ sid: SessionID) {
        guard var st = promptSync[sid] else { return }
        let wait = Self.promptQuiet - Date().timeIntervalSince(st.lastOutputAt)
        if wait > 0.02 {
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.promptSyncFire(sid) }
            return
        }
        st.scheduled = false
        promptSync[sid] = st
        syncPrompt(sid)
    }

    func screenPrompt(_ sid: SessionID) -> (prompt: ScreenPrompt?, hasMenu: Bool, waiting: Bool)? {
        guard let l = live[sid], !l.exited, let m = l.model, let s = sessions[sid] else { return nil }
        let lines = m.screenText().components(separatedBy: "\n")
        let window = ScreenPromptReader.bottom(lines)
        return (ScreenPromptReader.read(harness: s.harnessID, lines: lines), ScreenPromptReader.menu(window, needsCursor: false) != nil,
                ScreenPromptReader.waits(window, harness: s.harnessID))
    }

    /// The card for a dialog on screen whose choices no reader could make out. Every client shows it
    /// (the phones too), and the Mac's Reader adds a way to the terminal.
    static let terminalWaitTitle = "Waiting on a prompt in the terminal"

    func terminalWaitCard(sessionID: SessionID, id: AttentionID = UUID().uuidString, createdAt: Date) -> Attention {
        Attention(id: id, sessionID: sessionID, kind: .question, title: Self.terminalWaitTitle,
                  detail: "The agent stopped on a prompt the chat view can't show. Answer it in the terminal.",
                  createdAt: createdAt)
    }

    /// Claude's folder trust card (StatusTrust.swift), answered with its own keys. Antigravity reports a
    /// "Trust this folder?" of its own over OSC 7501; that one is an ordinary menu synced from the screen.
    func isClaudeTrustCard(_ a: Attention) -> Bool {
        a.title.hasPrefix("Trust this folder") && sessions[a.sessionID]?.harnessID == "claude"
    }

    /// Cards sync may take over: menus, not tool calls' own prompts or Claude's trust question.
    private func syncableCard(_ sid: SessionID) -> Attention? {
        attention.values
            .filter { $0.sessionID == sid && ($0.kind == .permission || $0.kind == .question) && !isToolOwned($0.id)
                      && !isClaudeTrustCard($0) }
            .sorted { $0.createdAt > $1.createdAt }.first
    }

    func syncPrompt(_ sid: SessionID) {
        guard let read = screenPrompt(sid), var s = sessions[sid], s.state != .exited else { return }
        var st = promptSync[sid, default: PromptSyncState()]
        defer { promptSync[sid] = st }
        let now = Date()
        if let until = st.ownKeysUntil {
            if now < until {
                // One deferred sync, however many redraws ask meanwhile.
                if !st.scheduled {
                    st.scheduled = true
                    queue.asyncAfter(deadline: .now() + until.timeIntervalSince(now) + 0.05) { [weak self] in self?.promptSyncFire(sid) }
                }
                return
            }
            st.ownKeysUntil = nil
        }

        // A hook holds this session's prompt and its card says exactly what is asked.
        if permissions.covers(sid) { st.missSince = nil; st.menuSince = nil; st.pending = nil; st.failedSignature = nil; return }
        if read.prompt == nil, !read.waiting { st.menuSince = nil }
        if let failed = st.failedSignature, read.prompt?.signature != failed { st.failedSignature = nil }
        // The answer is still being checked (`verifyScreenAnswer`): its menu gets no new card meanwhile.
        if let pend = st.pending {
            if read.prompt?.signature == pend.signature { return }
            st.pending = nil
        }

        // Claude's own folder trust question has its card and keys in StatusTrust.swift.
        if s.harnessID == "claude", ScreenPromptReader.isWorkspaceTrust(read.prompt)
            || attention.values.contains(where: { $0.sessionID == sid && isClaudeTrustCard($0) }) { return }

        let open = syncableCard(sid)
        guard let p = read.prompt else {
            if let w = st.waitCard {
                guard attention[w] != nil else { st.waitCard = nil; return }
                if read.waiting { st.missSince = nil; return }
                // The dialog went (answered in the terminal): so does its card.
                recheck(sid)
                if goneLongEnough(&st, now) {
                    st.waitCard = nil
                    resolveAttention(w, by: .hook)
                    if s.state == .needsInput { s.state = .working; commit(s) }
                }
                return
            }
            // A dialog's key hint with choices no reader makes out: say the agent waits on the terminal,
            // unless something already says what it waits on, or the person is at the keyboard.
            if read.waiting, open == nil, s.harnessID != "generic",
               !attention.values.contains(where: { $0.sessionID == sid && $0.kind != .idle }),
               let l = live[sid], !typedJustNow(sid, l, &st, now) {
                if waitsForHook(sid, &st, now) { return }
                let a = terminalWaitCard(sessionID: sid, createdAt: now)
                st.waitCard = a.id; st.missSince = nil
                raise(a)
                s.state = .needsInput
                s.lastMessage = a.title
                commit(s)
                return
            }
            // No menu at all: whatever the card asked was answered elsewhere.
            // Only a card this sync raised or took over (it saw the menu): a hook or OSC card for a
            // menu no reader recognises stays until a hook, a status report or an answer ends it.
            if let a = open, !a.options.isEmpty, !read.hasMenu, a.id == st.card {
                recheck(sid)
                if goneLongEnough(&st, now) {
                    resolveAttention(a.id, by: .hook)
                    st.card = nil; st.prompt = nil
                    if s.state == .needsInput { s.state = .working; commit(s) }
                }
            } else {
                st.missSince = nil
            }
            return
        }
        st.missSince = nil
        if let a = open {
            // An answer typed twice did not move this menu: its card stays "answer in the terminal".
            if a.id == st.waitCard, st.failedSignature == p.signature { return }
            // The waiting card turns into the full one now that its choices can be read.
            if a.id == st.waitCard { st.waitCard = nil }
            let sameQuestion = st.card == a.id && st.prompt?.signature == p.signature
            let next = promptCard(p, sessionID: sid, id: a.id, version: sameQuestion ? a.version : a.version + 1, createdAt: a.createdAt)
            st.card = a.id; st.prompt = p
            if !sameQuestion || next.title != a.title || next.detail != a.detail || next.options != a.options || next.acceptsText != a.acceptsText {
                raise(next)
            }
            return
        }
        // A new menu with no card: raise one unless the person is using it at the keyboard.
        guard let l = live[sid], !typedJustNow(sid, l, &st, now) else { return }
        if waitsForHook(sid, &st, now) { return }
        let a = promptCard(p, sessionID: sid, id: UUID().uuidString, version: 1, createdAt: now)
        st.card = a.id; st.prompt = p
        raise(a)
        s.state = .needsInput
        s.lastMessage = p.title
        commit(s)
    }

    /// True while the person typed in the terminal within `promptTypingQuiet`: a menu up now may be
    /// their own. A menu that just sits there draws nothing more, so no output would bring the next
    /// read: one is set for the moment the quiet has lasted, and the menu gets its card then.
    private func typedJustNow(_ sid: SessionID, _ l: LiveSession, _ st: inout PromptSyncState, _ now: Date) -> Bool {
        let left = Self.promptTypingQuiet - now.timeIntervalSince(l.lastTypedAt)
        guard left > 0 else { return false }
        if !st.typingRecheck {
            st.typingRecheck = true
            queue.asyncAfter(deadline: .now() + left + 0.05) { [weak self] in
                self?.promptSync[sid]?.typingRecheck = false
                self?.syncPrompt(sid)
            }
        }
        return true
    }

    /// For a session whose hooks report prompts: true while the hook for a menu just seen may still be
    /// on its way. The screen is read again once the grace has passed, and believed if no hook came.
    private func waitsForHook(_ sid: SessionID, _ st: inout PromptSyncState, _ now: Date) -> Bool {
        guard status.sessions[sid]?.promptHooks == true else { return false }
        let since = st.menuSince ?? now
        st.menuSince = since
        let left = Self.promptHookGrace - now.timeIntervalSince(since)
        guard left > 0 else { return false }
        queue.asyncAfter(deadline: .now() + left + 0.05) { [weak self] in self?.syncPrompt(sid) }
        return true
    }

    /// Reads the screen again once the "gone" window has passed (no output may come to trigger it).
    private func recheck(_ sid: SessionID) {
        queue.asyncAfter(deadline: .now() + Self.promptGoneAfter + 0.1) { [weak self] in self?.syncPrompt(sid) }
    }

    private func goneLongEnough(_ st: inout PromptSyncState, _ now: Date) -> Bool {
        guard let since = st.missSince else {
            st.missSince = now
            return false
        }
        return now.timeIntervalSince(since) >= Self.promptGoneAfter
    }

    func promptCard(_ p: ScreenPrompt, sessionID: SessionID, id: AttentionID, version: Int, createdAt: Date) -> Attention {
        let options = p.options.enumerated().map { i, o in
            AttentionOption(id: "s\(i)", label: p.multiSelect && !o.isDone ? (o.checked == true ? "☑ " : "☐ ") + o.label : o.label,
                            keystrokes: "", isPrimary: o.isPrimary, role: o.role(in: p.kind))
        }
        var lines: [String] = []
        if let n = p.steps, n > 1 { lines.append(p.step.map { "Question \($0) of \(n)" } ?? "\(n) questions") }
        if let d = p.detail { lines.append(d) }
        if p.multiSelect { lines.append("Pick any, then \(p.options.last(where: \.isDone)?.label ?? "Submit").") }
        for o in p.options where !o.isDone {
            if let d = o.detail, d != o.label { lines.append("\(o.label): \(d)") }
        }
        return Attention(id: id, sessionID: sessionID, kind: p.kind == .permission ? .permission : .question, title: p.title,
                         detail: lines.isEmpty ? nil : lines.joined(separator: "\n"), options: options,
                         acceptsText: p.textBefore != nil, createdAt: createdAt, version: version)
    }

    /// Answers a card against a fresh read of the screen. Nil when the screen can't be read (the
    /// caller answers the old way); otherwise an error message, or "" when the keys were typed.
    func answerFromScreen(_ a: Attention, optionID: String?, text: String?, by kind: ClientKind) -> String? {
        // Nothing to type for it: a bare Return would pick whatever the dialog has selected.
        if a.kind == .question, a.options.isEmpty, !a.acceptsText, a.title == Self.terminalWaitTitle {
            return "Answer this prompt in the agent's terminal."
        }
        guard a.kind == .permission || a.kind == .question, !isToolOwned(a.id), !isClaudeTrustCard(a),
              !(a.options.isEmpty && optionID == nil),
              let read = screenPrompt(a.sessionID), let l = live[a.sessionID] else { return nil }
        var st = promptSync[a.sessionID, default: PromptSyncState()]
        let seen = st.card == a.id
        guard let p = read.prompt else {
            // Refuse only when this card's menu was on screen and now isn't; a card the screen
            // never showed (or a menu no reader knows) answers with its own keys.
            guard seen, !read.hasMenu else { return nil }
            resolveAttention(a.id, by: .hook)
            promptSync[a.sessionID]?.card = nil
            return "That prompt is no longer open on the agent's screen."
        }
        // A hook card answered before the first read still has the hook's own options and keys.
        if !seen, let optionID, !optionID.hasPrefix("s") { return nil }
        // Otherwise the menu on screen is the one it means.
        if !seen, !config.terminalFirst, (p.kind == .permission) == (a.kind == .permission) {
            st.card = a.id; st.prompt = p
        }
        // The card was raised for this prompt (by sync, or a hook card sync took over).
        guard st.card == a.id, st.prompt?.signature == p.signature else {
            st.card = a.id; st.prompt = p
            promptSync[a.sessionID] = st
            raise(promptCard(p, sessionID: a.sessionID, id: a.id, version: a.version + 1, createdAt: a.createdAt))
            return "The agent is showing a different prompt now. The card has been updated, so check it and answer again."
        }
        let keys: [String]
        var done = true
        var picked: Int?
        if let optionID {
            guard let i = Int(optionID.dropFirst()), optionID.hasPrefix("s"), p.options.indices.contains(i) else { return "unknown option" }
            let o = p.options[i]
            keys = o.keys
            picked = i
            // A tick keeps the card open; sync updates its boxes from the screen.
            if p.multiSelect, !o.isDone { done = false }
        } else if let text, let k = p.keys(forText: text) {
            keys = k
        } else {
            return "this prompt does not take text"
        }
        guard !keys.isEmpty else { return "JoinerCode has no keys for that choice. Answer it in the agent's terminal." }
        if done {
            st.card = nil; st.prompt = nil
            st.pending = PendingScreenAnswer(signature: p.signature, option: picked, text: picked == nil ? text : nil, typedAt: Date())
            promptSync[a.sessionID] = st
            resolveAttention(a.id, by: kind)
            if var s = sessions[a.sessionID], s.state == .needsInput { s.state = .working; commit(s) }
        }
        // After the bookkeeping, so this answer's own changes don't stop its later keys.
        // An arrow and Return can straddle a redraw without a hook or card change.
        // Re-read the menu for delayed selections. Free text intentionally enters
        // another screen, so it continues to use the existing key epoch.
        typePromptKeys(keys, into: l, expectedMenu: picked.map { (p.signature, $0) })
        if done { verifyScreenAnswerSoon(a.sessionID, keys: keys.count) }
        return ""
    }

    func typePromptKeys(_ keys: [String], into l: LiveSession, expectedMenu: (String, Int)? = nil, trustSelection: Bool? = nil) {
        typeKeys(keys.enumerated().map { (Data($0.element.utf8), 0.25 * Double($0.offset)) },
                 into: l, expectedMenu: expectedMenu, trustSelection: trustSelection)
    }

    // MARK: Checking that an answer landed

    private func verifyScreenAnswerSoon(_ sid: SessionID, keys: Int) {
        let after = 0.25 * Double(max(0, keys - 1)) + Self.promptVerifyAfter
        queue.asyncAfter(deadline: .now() + after) { [weak self] in self?.verifyScreenAnswer(sid) }
    }

    /// Reads the screen after an answer's keys. The menu gone or another one up: it landed. The same
    /// menu with nothing drawn since the keys: they were lost, so they are typed once more from this
    /// read. The same menu after something was drawn is either a half-taken answer or the agent asking
    /// the same thing again, and typing again could approve what nobody approved: it gets a new card.
    func verifyScreenAnswer(_ sid: SessionID) {
        guard var st = promptSync[sid], var pend = st.pending else { return }
        func finish(_ change: (inout PromptSyncState) -> Void = { _ in }) {
            st.pending = nil
            change(&st)
            promptSync[sid] = st
        }
        guard let read = screenPrompt(sid), let l = live[sid], !l.exited, var s = sessions[sid], s.state != .exited,
              !permissions.covers(sid), let p = read.prompt, p.signature == pend.signature else { finish(); return }
        guard st.lastOutputAt <= pend.typedAt else {
            finish()
            syncPrompt(sid)
            return
        }
        let again: [String]? = pend.option.map { p.options.indices.contains($0) ? p.options[$0].keys : [] }
            ?? pend.text.flatMap { p.keys(forText: $0) }
        if pend.attempt == 1, let again, !again.isEmpty {
            log("session \(sid.prefix(8)): the answer's keys did not move \"\(p.title.prefix(40))\", typing them again")
            pend.attempt = 2
            pend.typedAt = Date()
            st.pending = pend
            promptSync[sid] = st
            typePromptKeys(again, into: l, expectedMenu: pend.option.map { (p.signature, $0) })
            verifyScreenAnswerSoon(sid, keys: again.count)
            return
        }
        log("session \(sid.prefix(8)): the answer did not land on \"\(p.title.prefix(40))\", asking for the terminal")
        var card = terminalWaitCard(sessionID: sid, createdAt: Date())
        card.detail = "JoinerCode typed your answer twice and the prompt is still open. Answer it in the terminal."
        finish { $0.waitCard = card.id; $0.card = nil; $0.prompt = nil; $0.failedSignature = p.signature; $0.missSince = nil }
        raise(card)
        s.state = .needsInput
        s.lastMessage = card.title
        commit(s)
    }

    /// A card whose answer JoinerCode has no way to deliver becomes the "answer in the terminal" card,
    /// in place, so the person is told instead of watching the card go and nothing happen.
    func answerInTerminalInstead(_ a: Attention, detail: String) {
        var card = terminalWaitCard(sessionID: a.sessionID, id: a.id, createdAt: a.createdAt)
        card.detail = detail
        card.version = a.version + 1
        var st = promptSync[a.sessionID, default: PromptSyncState()]
        st.waitCard = a.id; st.card = nil; st.prompt = nil; st.missSince = nil
        promptSync[a.sessionID] = st
        if status.sessions[a.sessionID]?.blockedAttentionID == a.id { status.sessions[a.sessionID]?.blockedAttentionID = nil }
        raise(card)
    }
}
