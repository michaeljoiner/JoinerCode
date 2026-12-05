import Foundation
import JoinerProtocol

// Claude Code's AskUserQuestion, answered from the Mac, a phone or a notification.
//
// The question arrives as a PermissionRequest hook, which the daemon holds open (PermissionHooks.swift).
// The daemon shows one card per question with the real options, collects the answers, and sends them
// back through the hook as `updatedInput.answers`: question text to the chosen label, several labels
// joined with ", ", or the owner's own words. Nothing is typed into the terminal. Its menu stays up
// the whole time, and an answer given there ends the hook like any prompt answered in the terminal.

/// An AskUserQuestion call being answered card by card: which question is showing, what is ticked
/// on it, and the answers so far.
struct ClaudeQuestionFlow: Equatable, Sendable {
    struct Option: Equatable, Sendable {
        var label: String
        var description: String?
    }
    struct Question: Equatable, Sendable {
        var text: String
        var header: String?
        var options: [Option]
        var multiSelect: Bool
    }

    /// What an answer to the current question did.
    enum Step: Equatable, Sendable {
        /// A box was ticked or cleared; the same question stays up.
        case ticked
        /// The next question is up.
        case next
        /// Every question is answered: question text to answer.
        case finished([String: String])
    }

    let questions: [Question]
    var index = 0
    /// Ticked options on the current multiple-choice question.
    var ticked: Set<Int> = []
    var answers: [String: String] = [:]
    var version = 1

    /// Nil when the input holds no question this code can show whole: a card that left one out would
    /// send back an incomplete set of answers.
    init?(toolInput: [String: Any]) {
        let raw = toolInput["questions"] as? [[String: Any]] ?? []
        let qs = raw.compactMap { q -> Question? in
            guard let text = (q["question"] as? String).flatMap(Self.nonEmpty) else { return nil }
            let options = (q["options"] as? [[String: Any]] ?? []).compactMap { o -> Option? in
                guard let label = (o["label"] as? String).flatMap(Self.nonEmpty) else { return nil }
                return Option(label: label, description: (o["description"] as? String).flatMap(Self.nonEmpty))
            }
            // A question with no options is still a question: its card takes a typed answer.
            return Question(text: text, header: (q["header"] as? String).flatMap(Self.nonEmpty),
                            options: options, multiSelect: q["multiSelect"] as? Bool ?? false)
        }
        guard !qs.isEmpty, qs.count == raw.count else { return nil }
        questions = qs
    }

    private static func nonEmpty(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    var current: Question { questions[index] }
    private var isLast: Bool { index == questions.count - 1 }

    static let doneID = "done"
    static func optionID(_ i: Int) -> String { "o\(i)" }

    /// The card for the current question. `payload` is the hook's, for who asked and in which turn.
    func attention(sessionID: SessionID, id: AttentionID, payload: [String: Any], createdAt: Date) -> Attention {
        let q = current
        var options = q.options.enumerated().map { i, o in
            AttentionOption(id: Self.optionID(i), label: q.multiSelect ? (ticked.contains(i) ? "☑ " : "☐ ") + o.label : o.label,
                            keystrokes: "", isPrimary: !q.multiSelect && i == 0, role: .other)
        }
        if q.multiSelect {
            options.append(AttentionOption(id: Self.doneID, label: isLast ? "Submit" : "Next question", keystrokes: "",
                                           isPrimary: true, role: .other))
        }
        var request = AttentionRequest(tool: ReadableToolName.question, multiSelect: q.multiSelect ? true : nil)
        PermissionCard.fill(&request, from: payload)
        var lines: [String] = []
        let step = questions.count > 1 ? "Question \(index + 1) of \(questions.count)" : nil
        let head = [q.header, step].compactMap { $0 }.joined(separator: " · ")
        if !head.isEmpty { lines.append(head) }
        if q.multiSelect { lines.append("Pick any, then \(isLast ? "Submit" : "Next question").") }
        for o in q.options {
            if let d = o.description, d != o.label { lines.append("\(o.label): \(d)") }
        }
        if let who = PermissionCard.asker(request) { lines.append(who) }
        var a = Attention(id: id, sessionID: sessionID, kind: .question, title: q.text,
                          detail: lines.isEmpty ? nil : lines.joined(separator: "\n"),
                          options: options, acceptsText: true, createdAt: createdAt, version: version)
        a.request = request
        // Answering a question changes nothing on the Mac by itself.
        a.risk = .low
        return a
    }

    /// Applies an answer to the current question, or returns nil when the option isn't on it. Typed
    /// text is the answer in the owner's own words; on a multiple-choice question it joins the ticked options.
    mutating func answer(optionID: String?, text: String?) -> Step? {
        let q = current
        let picked: [String]
        if let optionID {
            if q.multiSelect, optionID == Self.doneID {
                picked = ticked.sorted().map { q.options[$0].label }
            } else {
                guard let i = q.options.indices.first(where: { Self.optionID($0) == optionID }) else { return nil }
                if q.multiSelect {
                    // A tick stays on this question: same card, same version, new labels.
                    if ticked.contains(i) { ticked.remove(i) } else { ticked.insert(i) }
                    return .ticked
                }
                picked = [q.options[i].label]
            }
        } else if let text {
            let line = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            picked = (q.multiSelect ? ticked.sorted().map { q.options[$0].label } : []) + [line]
        } else {
            return nil
        }
        answers[q.text] = picked.joined(separator: ", ")
        if isLast { return .finished(answers) }
        index += 1
        ticked = []
        version += 1
        return .next
    }

    /// The tool input to send back with the allow: the questions as asked, plus the answers.
    static func answeredInput(_ input: [String: Any], answers: [String: String]) -> [String: Any] {
        var out = input
        out["answers"] = answers
        return out
    }
}
