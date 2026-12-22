import Foundation

/// What the agent said right before it asked for permission, from the end of Claude's transcript. The hook's
/// payload carries the call but not the words around it.
enum PermissionReason {
    /// A request is written near the end; this much covers it without reading a long transcript.
    static let tailBytes: UInt64 = 96 * 1024
    static let cap = 240

    static func read(transcript path: String) -> String? {
        guard path.hasSuffix(".jsonl"), let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd() else { return nil }
        let start = end > tailBytes ? end - tailBytes : 0
        guard (try? h.seek(toOffset: start)) != nil, let data = try? h.read(upToCount: Int(tailBytes)) else { return nil }
        return lastWords(in: data, cutAtStart: start > 0)
    }

    /// The main agent's last text since the last thing it was told. Nil when it asked without saying anything.
    static func lastWords(in data: Data, cutAtStart: Bool = false) -> String? {
        var lines = data.split(separator: 0x0A)
        if cutAtStart, !lines.isEmpty { lines.removeFirst() }
        for line in lines.reversed() {
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  o["isSidechain"] as? Bool != true, let m = o["message"] as? [String: Any] else { continue }
            let parts = m["content"] as? [[String: Any]] ?? []
            switch o["type"] as? String {
            case "assistant":
                let text = parts.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: " ")
                if let s = lastSentence(text) { return s }
            case "user":
                // A tool's result or a new message: what was said before it was about something else.
                return nil
            default: continue
            }
        }
        return nil
    }

    /// The last paragraph as running text.
    static func lastSentence(_ text: String) -> String? {
        guard let p = text.components(separatedBy: "\n\n").last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        let t = p.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return t.count > cap ? String(t.prefix(cap - 1)) + "…" : t
    }
}
