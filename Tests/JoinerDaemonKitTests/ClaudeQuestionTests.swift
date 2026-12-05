import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

/// AskUserQuestion answered card by card: the answers go back through the PermissionRequest hook as
/// `updatedInput.answers`, in the shape Claude Code's hooks reference gives.
@Suite struct ClaudeQuestionTests {
    static let twoQuestions = #"{"questions":[{"question":"Pick a color","header":"Color","multiSelect":false,"options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Blue"}]},{"question":"Pick sizes","header":"Sizes","multiSelect":true,"options":[{"label":"Small"},{"label":"Medium"},{"label":"Large"}]}]}"#

    static func input(_ json: String) throws -> [String: Any] {
        try #require((try JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])
    }

    static func flow(_ json: String) throws -> ClaudeQuestionFlow {
        try #require(ClaudeQuestionFlow(toolInput: try input(json)))
    }

    static func card(_ f: ClaudeQuestionFlow, payload: [String: Any] = [:]) -> Attention {
        f.attention(sessionID: "s", id: "a1", payload: payload, createdAt: Date(timeIntervalSince1970: 0))
    }

    @Test func cardShowsTheQuestionWithItsOptions() throws {
        let a = Self.card(try Self.flow(Self.twoQuestions))
        #expect(a.kind == .question && a.acceptsText && a.title == "Pick a color")
        #expect(a.options.map(\.label) == ["Red", "Blue"])
        #expect(a.options.allSatisfy { $0.keystrokes.isEmpty && $0.role == .other })
        // The header and progress, then descriptions that say more than the label.
        #expect(a.detail == "Color · Question 1 of 2\nRed: Warm")
        #expect(a.request?.tool == "AskUserQuestion" && a.request?.multiSelect == nil)
        #expect(a.risk == .low)
    }

    @Test func aSubagentsQuestionSaysWhoAsks() throws {
        let a = Self.card(try Self.flow(Self.twoQuestions), payload: ["agent_id": "ag1", "agent_type": "Explore", "prompt_id": "p1"])
        #expect(a.request?.agentID == "ag1" && a.request?.agentType == "Explore" && a.request?.promptID == "p1")
        #expect(a.detail?.hasSuffix("Asked by the Explore subagent.") == true)
    }

    @Test func answersAreCollectedQuestionByQuestion() throws {
        var f = try Self.flow(Self.twoQuestions)
        // Single choice: the pick is the answer and the next question comes up.
        #expect(f.answer(optionID: "o1", text: nil) == .next)
        #expect(f.version == 2 && f.current.text == "Pick sizes")

        // Multiple choice: picks toggle and the card stays, with ticks and the same version.
        #expect(f.answer(optionID: "o2", text: nil) == .ticked)
        #expect(f.answer(optionID: "o0", text: nil) == .ticked)
        #expect(f.version == 2)
        let card = Self.card(f)
        #expect(card.options.map(\.label) == ["☑ Small", "☐ Medium", "☑ Large", "Submit"])
        #expect(card.request?.multiSelect == true)
        // A second pick of the same option clears it.
        #expect(f.answer(optionID: "o0", text: nil) == .ticked)
        #expect(f.answer(optionID: "o1", text: nil) == .ticked)

        // Done: labels in the order the question lists them, joined with ", ".
        #expect(f.answer(optionID: ClaudeQuestionFlow.doneID, text: nil) == .finished(["Pick a color": "Blue", "Pick sizes": "Medium, Large"]))
    }

    @Test func typedAnswersAreTheOwnersWords() throws {
        var f = try Self.flow(Self.twoQuestions)
        #expect(f.answer(optionID: nil, text: "Green\nplease") == .next)
        #expect(f.answer(optionID: "o0", text: nil) == .ticked)
        // On a multiple-choice question the typed answer joins what is ticked.
        #expect(f.answer(optionID: nil, text: "XL") == .finished(["Pick a color": "Green please", "Pick sizes": "Small, XL"]))
    }

    @Test func aLoneQuestionFinishesWithItsFirstAnswer() throws {
        var f = try Self.flow(#"{"questions":[{"question":"Ship it?","header":"Ship","options":[{"label":"Yes"},{"label":"No"}]}]}"#)
        #expect(f.answer(optionID: "o9", text: nil) == nil)
        #expect(f.answer(optionID: nil, text: "  ") == nil)
        #expect(f.answer(optionID: nil, text: nil) == nil)
        #expect(f.answer(optionID: "o0", text: nil) == .finished(["Ship it?": "Yes"]))
    }

    @Test func unreadableQuestionsAreLeftToTheTerminal() {
        #expect(ClaudeQuestionFlow(toolInput: [:]) == nil)
        // One question without its text: a card that left it out would send back half the answers.
        let input: [String: Any] = ["questions": [["question": "Pick", "options": [["label": "A"]]], ["options": [["label": "B"]]]]]
        #expect(ClaudeQuestionFlow(toolInput: input) == nil)
    }

    /// A question with no options used to end the whole flow with no card. It takes a typed answer.
    @Test func aQuestionWithNoOptionsTakesATypedAnswer() throws {
        let input: [String: Any] = ["questions": [["question": "Pick", "options": [["label": "A"]]], ["question": "What name?"]]]
        var f = try #require(ClaudeQuestionFlow(toolInput: input))
        #expect(f.answer(optionID: "o0", text: nil) == .next)
        let a = f.attention(sessionID: "s", id: "a", payload: [:], createdAt: Date())
        #expect(a.title == "What name?" && a.options.isEmpty && a.acceptsText)
        #expect(f.answer(optionID: "o0", text: nil) == nil)
        #expect(f.answer(optionID: nil, text: "Ada") == .finished(["Pick": "A", "What name?": "Ada"]))
    }

    /// The hooks reference: "echo back the original `questions` array and add an `answers` object
    /// mapping each question's text to the chosen answer".
    @Test func theAnswerKeepsTheQuestionsAndAddsAnswers() throws {
        let asked = try Self.input(#"{"questions":[{"question":"Which framework?","header":"Framework","options":[{"label":"React","description":"Component library"},{"label":"Vue","description":"Progressive framework"}],"multiSelect":false}]}"#)
        var f = try #require(ClaudeQuestionFlow(toolInput: asked))
        guard case .finished(let answers)? = f.answer(optionID: "o0", text: nil) else { Issue.record("not finished"); return }
        let out = ClaudeQuestionFlow.answeredInput(asked, answers: answers)
        let expected = try Self.input(#"{"questions":[{"question":"Which framework?","header":"Framework","options":[{"label":"React","description":"Component library"},{"label":"Vue","description":"Progressive framework"}],"multiSelect":false}],"answers":{"Which framework?":"React"}}"#)
        #expect(NSDictionary(dictionary: out) == NSDictionary(dictionary: expected))
    }
}
