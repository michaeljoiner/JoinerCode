import Foundation
import JoinerProtocol
import JoinerCore

// Whether a message the owner sent from the Mac or a phone reached the agent, from the harness's own
// report instead of a guess. Claude Code runs UserPromptSubmit for every prompt it takes, with the
// prompt's text and its id; a message is delivered when a prompt carrying its text arrives, and not
// delivered when the agent sits idle with nothing left to type and no such prompt came.
//
// Harnesses without that hook aren't followed: the `.message` reply carries no `deliveryID`, and
// clients fall back to finding the text in the transcript (`ReadableFeedMerge.follow`).

/// Text as compared between a message sent to an agent and the prompt its harness reports.
enum DeliveryText {
    private static let imageMarker = try? NSRegularExpression(pattern: #" ?\[Image #\d+\]"#)
    private static let pasteWrapper = try? NSRegularExpression(pattern: #"^</?pasted_content\b[^>]*>$"#)

    /// The text's lines as compared: attached pictures left out (Claude swaps a pasted image path for
    /// an `[Image #1]` marker), the lines Claude puts around pasted text dropped, runs of whitespace as
    /// one space, blank lines gone.
    static func lines(_ text: String) -> [String] {
        var body = ReadableAttachments.split(text).text
        if let re = imageMarker {
            body = re.stringByReplacingMatches(in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "")
        }
        return body.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !line.isEmpty else { return nil }
            if let re = pasteWrapper, re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { return nil }
            return line
        }
    }

    /// Where `sent` sits in `prompt` as a run of whole lines. A prompt can carry several messages:
    /// the daemon types queued ones in one paste, and Claude submits what it queued together.
    static func range(of sent: [String], in prompt: [String]) -> Range<Int>? {
        guard !sent.isEmpty, sent.count <= prompt.count else { return nil }
        for start in 0...(prompt.count - sent.count) where Array(prompt[start..<(start + sent.count)]) == sent {
            return start..<(start + sent.count)
        }
        return nil
    }

    /// Whether the prompt shows a picture or one of the message's attachments. For a message that was
    /// nothing but attachments, which leaves no text to compare.
    static func carriesAttachment(of sent: String, prompt: String) -> Bool {
        if prompt.contains("[Image #") { return true }
        return ReadableAttachments.split(sent).paths.contains { prompt.contains(($0 as NSString).lastPathComponent) }
    }

    /// Slash commands, `!` shell lines and `#` notes are handled by the TUI itself and never arrive
    /// as a prompt, so nothing would confirm them.
    static func isFollowable(_ text: String) -> Bool {
        guard let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first else { return false }
        return !"/!#".contains(first)
    }
}

/// The messages being followed, for every session. Pure state: the daemon feeds it prompts and time.
struct DeliveryTracker {
    /// How long an idle agent with nothing left to type gets to report a message.
    static let idleTimeout: TimeInterval = 10
    /// How long a settled message stays in snapshots, for clients that reconnect.
    static let settledKeep: TimeInterval = 600
    static let notTakenReason = "The agent didn't take the message. It may still be in its input box."
    static let sessionEndedReason = "The session ended before the agent took the message."

    /// Oldest first.
    private(set) var records: [MessageDelivery] = []

    mutating func add(text: String, sessionID: SessionID, now: Date) -> MessageDelivery {
        records.removeAll { $0.state != .sending && now.timeIntervalSince($0.updatedAt) > Self.settledKeep }
        let d = MessageDelivery(sessionID: sessionID, text: text, sentAt: now)
        records.append(d)
        return d
    }

    func hasSending(_ sid: SessionID) -> Bool {
        records.contains { $0.sessionID == sid && $0.state == .sending }
    }

    /// The harness took a prompt: the messages it carries, oldest first, now delivered. Each message
    /// uses up its own lines of the prompt, so two identical messages need the text twice.
    mutating func promptSubmitted(_ prompt: String, promptID: String?, sessionID sid: SessionID, now: Date) -> [MessageDelivery] {
        var left = DeliveryText.lines(prompt)
        var out: [MessageDelivery] = []
        for i in records.indices where records[i].sessionID == sid && records[i].state == .sending {
            let sent = DeliveryText.lines(records[i].text)
            if sent.isEmpty {
                guard DeliveryText.carriesAttachment(of: records[i].text, prompt: prompt) else { continue }
            } else {
                guard let r = DeliveryText.range(of: sent, in: left) else { continue }
                left.removeSubrange(r)
            }
            records[i].state = .delivered
            records[i].promptID = promptID
            records[i].updatedAt = now
            out.append(records[i])
        }
        return out
    }

    /// Marks the session's messages sent by `cutoff` and still unreported as not delivered.
    mutating func expire(sessionID sid: SessionID, sentBy cutoff: Date, reason: String, now: Date) -> [MessageDelivery] {
        var out: [MessageDelivery] = []
        for i in records.indices where records[i].sessionID == sid && records[i].state == .sending && records[i].sentAt <= cutoff {
            records[i].state = .notDelivered
            records[i].reason = reason
            records[i].updatedAt = now
            out.append(records[i])
        }
        return out
    }

    mutating func forget(_ sid: SessionID) { records.removeAll { $0.sessionID == sid } }

    /// What a connecting client gets: everything still sending, and what settled recently.
    func snapshot(now: Date) -> [MessageDelivery]? {
        let recent = records.filter { $0.state == .sending || now.timeIntervalSince($0.updatedAt) <= Self.settledKeep }
        return recent.isEmpty ? nil : recent
    }
}

extension Daemon {
    /// Starts following a message the owner just sent, when the session's hooks will report it.
    /// Returns its delivery id for the `.message` reply, or nil when nothing would confirm it.
    func followDelivery(text: String, sessionID sid: SessionID) -> String? {
        guard let s = sessions[sid], s.harnessID == "claude", s.chatMode != true,
              status.sessions[sid]?.promptHooks == true, DeliveryText.isFollowable(text) else { return nil }
        let d = deliveries.add(text: DeliveryQueue.wrap(text, from: .user), sessionID: sid, now: Date())
        broadcast(.messageDelivery(d))
        watchDelivery(sid)
        return d.id
    }

    /// UserPromptSubmit from the main agent: the followed messages the prompt carries are delivered.
    func deliveryPromptSubmitted(_ prompt: String, promptID: String?, sessionID sid: SessionID) {
        guard deliveries.hasSending(sid) else { return }
        for d in deliveries.promptSubmitted(prompt, promptID: promptID, sessionID: sid, now: Date()) {
            broadcast(.messageDelivery(d))
        }
    }

    /// One check, `deliveryIdleTimeout` from now, while the session is idle with messages
    /// unreported. Leaving idle cancels it (`deliveryStateChanged`); nothing runs otherwise.
    func watchDelivery(_ sid: SessionID) {
        guard deliveryChecks[sid] == nil, deliveries.hasSending(sid),
              let s = sessions[sid], Self.isIdle(s.state) else { return }
        let armedAt = Date()
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.deliveryChecks[sid] = nil
            guard let s = self.sessions[sid], Self.isIdle(s.state) else { return }
            // Still queued here, so not typed yet: the flush that types it starts the wait again.
            if self.status.sessions[sid]?.delivery.items.contains(where: { $0.source == .user }) == true { return }
            // Its Enter is held (HeldEnter.swift): sending it starts the wait again, and its expiry settles it.
            if self.status.sessions[sid]?.heldEnter != nil { return }
            let expired = self.deliveries.expire(sessionID: sid, sentBy: armedAt, reason: DeliveryTracker.notTakenReason, now: Date())
            for d in expired { self.broadcast(.messageDelivery(d)) }
            if !expired.isEmpty { self.log("session \(sid.prefix(8)): \(expired.count) message(s) not delivered (no prompt reported)") }
            self.watchDelivery(sid)
        }
        deliveryChecks[sid] = check
        queue.asyncAfter(deadline: .now() + deliveryIdleTimeout, execute: check)
    }

    /// From `commit`: going idle starts the wait, leaving idle stops it, and an ended session's
    /// messages can no longer arrive.
    func deliveryStateChanged(old: Session?, new: Session) {
        guard old?.state != new.state, deliveries.hasSending(new.id) else { return }
        if new.state == .exited {
            deliveryChecks.removeValue(forKey: new.id)?.cancel()
            let lost = deliveries.expire(sessionID: new.id, sentBy: .distantFuture, reason: DeliveryTracker.sessionEndedReason, now: Date())
            for d in lost { broadcast(.messageDelivery(d)) }
        } else if Self.isIdle(new.state) {
            watchDelivery(new.id)
        } else {
            deliveryChecks.removeValue(forKey: new.id)?.cancel()
        }
    }

    func deliverySessionRemoved(_ sid: SessionID) {
        deliveryChecks.removeValue(forKey: sid)?.cancel()
        deliveries.forget(sid)
    }

    // MARK: Turn markers and notifications

    /// From every hook: the main agent's UserPromptSubmit starts a turn (and confirms the messages it
    /// carries), Stop and StopFailure end it. Clients get one small event each.
    func turnHook(event: String, payload: Data, sessionID sid: SessionID) {
        guard event == "UserPromptSubmit" || event == "Stop" || event == "StopFailure" else { return }
        let obj = HookJSON.object(payload) ?? [:]
        guard !Self.isSubagentEvent(obj) else { return }
        let promptID = (obj["prompt_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if event == "UserPromptSubmit" {
            broadcast(.turnMarker(TurnMarker(sessionID: sid, kind: .start, promptID: promptID)))
            if let prompt = obj["prompt"] as? String { deliveryPromptSubmitted(prompt, promptID: promptID, sessionID: sid) }
        } else {
            broadcast(.turnMarker(TurnMarker(sessionID: sid, kind: .end, promptID: promptID, failed: event == "StopFailure" ? true : nil)))
        }
    }

    /// A desktop notification the agent raised in its terminal (OSC 9 or OSC 777), passed on to
    /// clients. The same text again within a few seconds is dropped.
    func agentNotified(_ n: TerminalNotification, sessionID sid: SessionID) {
        guard sessions[sid] != nil else { return }
        let now = Date()
        var st = status.sessions[sid, default: SessionStatusState()]
        if let last = st.lastNotification, last.note == n, now.timeIntervalSince(last.at) < Self.notificationRepeatWindow { return }
        st.lastNotification = (n, now)
        status.sessions[sid] = st
        broadcast(.agentNotification(AgentNotification(sessionID: sid, title: n.title, body: n.body, at: now)))
    }

    static let notificationRepeatWindow: TimeInterval = 5
}
