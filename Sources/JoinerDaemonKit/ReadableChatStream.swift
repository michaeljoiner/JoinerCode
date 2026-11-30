import Foundation
import Synchronization
import JoinerProtocol

// Chat mode (Claude only): `claude -p --input-format stream-json --output-format stream-json
// --include-partial-messages` runs under the daemon's PTY and the Reader is its only UI. The transcript
// file still holds the finished turns; this reads the PTY's stream-json lines for the text arriving now.

/// Reads Claude's stream-json output lines and keeps the text blocks being written.
public struct ChatStreamParser {
    private var partial = Data()
    private var messageID = ""
    private var blocks: [Int: String] = [:]
    private var order: [Int] = []
    private var started: [Int: Date] = [:]
    /// Lines past this are not stream events worth holding on to (a huge init line).
    static let maxLine = 1 << 20

    /// Ids of live text before it shared the transcript's ids; older readers may still ask after one.
    static let idPrefix = "live-"

    /// The id of block `block` of API message `message`. The transcript parser gives the finished
    /// block the same id (`ClaudeTurnParser`), so the row a reader shows while the text streams is
    /// the row it keeps: nothing is listed twice and nothing is rebuilt when the transcript catches up.
    static func turnID(message: String, block: Int) -> String { "\(message)#\(block)" }

    /// The text blocks being written, as streaming agent turns.
    var turns: [ReadableTurn] {
        order.compactMap { i in
            guard let t = blocks[i], !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return ReadableTurn(id: Self.turnID(message: messageID, block: i), kind: .agent, text: t.trimmingCharacters(in: .whitespacesAndNewlines),
                                at: started[i] ?? Date(), streaming: true)
        }
    }

    /// True when `turns` changed.
    mutating func feed(_ data: Data, now: Date = Date()) -> Bool {
        partial.append(data)
        var changed = false
        // Walk the lines by index and drop what was used once, so a chunk of many lines stays linear.
        var start = partial.startIndex
        while let nl = partial[start...].firstIndex(of: 0x0A) {
            let line = partial[start..<nl]
            start = partial.index(after: nl)
            if line.count <= Self.maxLine, apply(line: Data(line), now: now) { changed = true }
        }
        if start > partial.startIndex { partial = Data(partial[start...]) }
        if partial.count > Self.maxLine { partial = Data() }
        return changed
    }

    mutating func apply(line: Data, now: Date) -> Bool {
        // Terminal output adds \r and sometimes escape sequences before the JSON.
        guard let brace = line.firstIndex(of: UInt8(ascii: "{")), line.count > 2,
              let obj = (try? JSONSerialization.jsonObject(with: line[brace...])) as? [String: Any],
              let type = obj["type"] as? String else { return false }
        if type == "result" { return reset() }
        guard type == "stream_event", obj["parent_tool_use_id"] is NSNull || obj["parent_tool_use_id"] == nil,
              let ev = obj["event"] as? [String: Any], let evType = ev["type"] as? String else { return false }
        switch evType {
        case "message_start":
            let changed = reset()
            messageID = ((ev["message"] as? [String: Any])?["id"] as? String) ?? UUID().uuidString
            return changed
        case "content_block_start":
            guard let i = ev["index"] as? Int, (ev["content_block"] as? [String: Any])?["type"] as? String == "text" else { return false }
            blocks[i] = ""; order.append(i); started[i] = now
            return false
        case "content_block_delta":
            guard let i = ev["index"] as? Int, let d = ev["delta"] as? [String: Any], d["type"] as? String == "text_delta",
                  let t = d["text"] as? String, blocks[i] != nil else { return false }
            blocks[i, default: ""] += t
            return true
        case "message_stop":
            // The transcript has (or is about to have) the finished blocks under the same ids;
            // `ReadableLiveSteps.replaceStreaming` keeps them shown until it does.
            return reset()
        default:
            return false
        }
    }

    private mutating func reset() -> Bool {
        let had = !blocks.isEmpty
        blocks = [:]; order = []; started = [:]
        return had
    }

    /// One user message as Claude's stream-json input expects it.
    public static func userMessage(_ text: String) -> Data {
        line(["type": "user", "message": ["role": "user", "content": [["type": "text", "text": text]]]])
    }

    public static func interrupt() -> Data {
        line(["type": "control_request", "request_id": "joiner-\(UUID().uuidString.prefix(8))", "request": ["subtype": "interrupt"]])
    }

    private static func line(_ obj: [String: Any]) -> Data {
        var d = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        d.append(0x0A)
        return d
    }
}

/// Parser state per chat session, and the time of the last push, so tokens coalesce.
final class ChatStreamState: @unchecked Sendable {
    var parser = ChatStreamParser()
    var lastPush = Date.distantPast
    var pushPending = false
}

enum ChatStreams {
    static let states = Mutex<[SessionID: ChatStreamState]>([:])
    /// How often a page is pushed while text streams in.
    static let pushInterval: TimeInterval = 0.12

    static func state(_ id: SessionID) -> ChatStreamState {
        states.withLock { s in
            if let x = s[id] { return x }
            let x = ChatStreamState(); s[id] = x; return x
        }
    }
}

extension Daemon {
    /// Called with every chunk of a session's PTY output. Only chat-mode sessions with a reader looking
    /// do any work. Daemon queue.
    func readableChatOutput(_ l: LiveSession, _ chunk: Data) {
        guard sessions[l.id]?.chatMode == true else { return }
        let sid = l.id
        guard let src = readable.sources[sid], src.leaseActive else {
            ChatStreams.states.withLock { $0[sid] = nil }
            return
        }
        let st = ChatStreams.state(sid)
        guard st.parser.feed(chunk) else { return }
        let turns = st.parser.turns
        // The source's state lives on its queue; a refetch after the push below queues behind this.
        src.queue.async { src.liveSteps.replaceStreaming(turns) }
        let wait = max(0, st.lastPush.addingTimeInterval(ChatStreams.pushInterval).timeIntervalSinceNow)
        if wait == 0 {
            st.lastPush = Date()
            broadcast(.turnsChanged(sessionID: sid))
        } else if !st.pushPending {
            st.pushPending = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                st.pushPending = false
                st.lastPush = Date()
                self?.broadcast(.turnsChanged(sessionID: sid))
            }
        }
    }
}
