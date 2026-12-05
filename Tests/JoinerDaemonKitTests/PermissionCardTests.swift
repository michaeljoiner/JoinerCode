import Testing
import Foundation
import JoinerProtocol
import JoinerCore
@testable import JoinerDaemonKit

/// Cards and answers for hooks the daemon holds (PermissionCards.swift), with payloads in the shapes
/// Claude Code 2.1.326 sends.
@Suite struct PermissionCardTests {
    static func object(_ json: String) throws -> [String: Any] {
        try #require((try JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any])
    }

    static func same(_ a: [String: Any]?, _ json: String) throws -> Bool {
        guard let a else { return false }
        return NSDictionary(dictionary: a) == NSDictionary(dictionary: try object(json))
    }

    static let bash = #"""
    {"session_id":"abc123","prompt_id":"550e8400-e29b-41d4-a716-446655440000","transcript_path":"/t.jsonl","cwd":"/w",
     "permission_mode":"default","hook_event_name":"PermissionRequest","tool_name":"Bash",
     "tool_input":{"command":"rm -rf node_modules","description":"Remove node_modules directory"},
     "permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"rm -rf node_modules"}],"behavior":"allow","destination":"localSettings"}]}
    """#

    // MARK: Keys

    @Test func aKeyIsSessionAgentPromptToolAndInput() throws {
        let p = try Self.object(Self.bash)
        let key = try #require(HeldRequestKey(event: "PermissionRequest", payload: p, sessionID: "s1"))
        #expect(key.sessionID == "s1" && key.agentID == "" && key.promptID == "550e8400-e29b-41d4-a716-446655440000" && key.tool == "Bash")
        #expect(key.inputHash.count == 16)
        // The hook that ends the request carries the same fields, in any key order.
        let post = try Self.object(#"{"prompt_id":"550e8400-e29b-41d4-a716-446655440000","tool_name":"Bash","tool_use_id":"toolu_1","tool_input":{"description":"Remove node_modules directory","command":"rm -rf node_modules"}}"#)
        #expect(HeldRequestKey(event: "PostToolUse", payload: post, sessionID: "s1") == key)
    }

    @Test func subagentsTurnsAndInputsKeepRequestsApart() throws {
        let p = try Self.object(Self.bash)
        let base = try #require(HeldRequestKey(event: "PermissionRequest", payload: p, sessionID: "s1"))
        var other = p
        other["agent_id"] = "agent-7"
        let sub = try #require(HeldRequestKey(event: "PermissionRequest", payload: other, sessionID: "s1"))
        #expect(sub != base && sub.agentID == "agent-7" && !sub.sameCall(as: base))
        other = p
        other["prompt_id"] = "another-turn"
        #expect(HeldRequestKey(event: "PermissionRequest", payload: other, sessionID: "s1") != base)
        other = p
        other["tool_input"] = ["command": "rm -rf build"]
        let changed = try #require(HeldRequestKey(event: "PermissionRequest", payload: other, sessionID: "s1"))
        #expect(changed != base && changed.sameCall(as: base))
        #expect(HeldRequestKey(event: "PermissionRequest", payload: p, sessionID: "s2") != base)
        #expect(HeldRequestKey(event: "PermissionRequest", payload: ["tool_input": ["command": "ls"]], sessionID: "s1") == nil)
    }

    @Test func anElicitationIsKeyedByItsServer() throws {
        let form = try Self.object(#"{"mcp_server_name":"issue-tracker","message":"Project key?","mode":"form","requested_schema":{"type":"object","properties":{"project_key":{"type":"string"}}}}"#)
        let key = try #require(HeldRequestKey(event: "Elicitation", payload: form, sessionID: "s"))
        #expect(key.tool == "mcp:issue-tracker")
        let result = try Self.object(#"{"mcp_server_name":"issue-tracker","action":"accept","content":{"project_key":"DOCS"},"mode":"form"}"#)
        let done = try #require(HeldRequestKey(event: "ElicitationResult", payload: result, sessionID: "s"))
        #expect(done.sameCall(as: key))
        #expect(HeldRequestKey(event: "Elicitation", payload: [:], sessionID: "s") == nil)
    }

    // MARK: Typed text

    @Test func textOnAnApprovalDeniesWithTheReason() throws {
        let bash = try Self.object(Self.bash)
        let deny = try #require(PermissionCard.answer(text: " use pnpm,\nnot npm ", payload: bash)?["permission"] as? [String: Any])
        #expect(deny["behavior"] as? String == "deny")
        #expect(deny["message"] as? String == "The user denied this request and said: use pnpm, not npm")
        #expect(PermissionCard.answer(text: "  \n ", payload: bash) == nil)
        // On a plan the text is what to change, as the terminal's "Tell Claude what to change" row sends.
        let plan: [String: Any] = ["tool_name": "ExitPlanMode", "tool_input": ["plan": "1. Do it"]]
        let change = try #require(PermissionCard.answer(text: "skip step 2", payload: plan)?["permission"] as? [String: Any])
        #expect(change["behavior"] as? String == "deny" && change["message"] as? String == "The user wants the plan changed: skip step 2")
        #expect(PermissionCard.attention(payload: plan, sessionID: "s", id: "a")?.acceptsText == true)
    }

    // MARK: Cards

    @Test func aBashCardShowsTheCommandAndOffersAlwaysAllow() throws {
        let a = try #require(PermissionCard.attention(payload: try Self.object(Self.bash), sessionID: "s", id: "a"))
        // Typed text refuses and says why.
        #expect(a.kind == .permission && a.title == "Allow Bash?" && a.acceptsText)
        #expect(a.detail == "rm -rf node_modules\nAlways allow: allow Bash(rm -rf node_modules) in this project (your local settings)")
        #expect(a.options.map(\.id) == ["allow", "always", "deny"])
        #expect(a.options.map(\.role) == [.allow, .allowAlways, .deny])
        #expect(a.options.allSatisfy { $0.keystrokes.isEmpty })
        #expect(a.allowOption?.id == "allow" && a.denyOption?.id == "deny")
        #expect(a.request?.tool == "Bash" && a.request?.command == "rm -rf node_modules")
        #expect(a.request?.promptID == "550e8400-e29b-41d4-a716-446655440000" && a.request?.agentID == nil)
        #expect(a.risk == .high)
    }

    @Test func withoutSuggestionsThereIsNoAlwaysAllow() throws {
        var p = try Self.object(Self.bash)
        p["permission_suggestions"] = nil
        let a = try #require(PermissionCard.attention(payload: p, sessionID: "s", id: "a"))
        #expect(a.options.map(\.role) == [.allow, .deny])
        #expect(a.detail == "rm -rf node_modules")
        #expect(PermissionCard.answer(optionID: "always", payload: p) == nil)
    }

    @Test func anEditCardShowsThePathAndADiff() throws {
        let p = try Self.object(#"{"tool_name":"Edit","tool_input":{"file_path":"/w/a.swift","old_string":"let a = 1\nlet b = 2\nlet c = 3","new_string":"let a = 1\nlet b = 20\nlet c = 3"}}"#)
        let a = try #require(PermissionCard.attention(payload: p, sessionID: "s", id: "a"))
        #expect(a.title == "Allow Edit?")
        #expect(a.request?.path == "/w/a.swift" && a.request?.diff == "-let b = 2\n+let b = 20")
        #expect(a.detail == "/w/a.swift\n-let b = 2\n+let b = 20")
        #expect(a.risk == .high)
    }

    @Test func aWriteCardPreviewsTheNewFileWithinTheCap() throws {
        let content = (1...200).map { "line \($0)" }.joined(separator: "\n")
        let a = try #require(PermissionCard.attention(payload: ["tool_name": "Write", "tool_input": ["file_path": "/w/new.txt", "content": content]],
                                                      sessionID: "s", id: "a"))
        let diff = try #require(a.request?.diff).components(separatedBy: "\n")
        #expect(diff.count == AttentionRequest.diffLineCap + 1)
        #expect(diff.first == "+line 1" && diff.last == "… 140 more lines")
        #expect((a.detail ?? "").count <= PermissionCard.detailCap)
    }

    @Test func aFetchCardLeadsWithTheDomain() throws {
        let a = try #require(PermissionCard.attention(payload: ["tool_name": "WebFetch", "tool_input": ["url": "https://docs.example.com/a/b?q=1", "prompt": "Summarize"]],
                                                      sessionID: "s", id: "a"))
        #expect(a.request?.domain == "docs.example.com" && a.request?.url == "https://docs.example.com/a/b?q=1")
        #expect(a.detail == "docs.example.com\nhttps://docs.example.com/a/b?q=1")
        #expect(a.risk == .low)
    }

    @Test func riskFollowsWhatTheToolCanDo() throws {
        func risk(_ tool: String, _ input: [String: Any]) -> AttentionRisk? {
            PermissionCard.attention(payload: ["tool_name": tool, "tool_input": input], sessionID: "s", id: "a")?.risk
        }
        for tool in ["Read", "Grep", "Glob", "LS", "WebFetch", "WebSearch"] { #expect(risk(tool, [:]) == .low, "\(tool)") }
        for tool in ["Edit", "Write", "MultiEdit", "NotebookEdit", "mcp__github__create_issue", "ExitPlanMode", "Agent"] {
            #expect(risk(tool, [:]) == .high, "\(tool)")
        }
        // A shell command is low only when it provably just reads.
        #expect(risk("Bash", ["command": "git status"]) == .low)
        #expect(risk("Bash", ["command": "npm test"]) == .high)
        #expect(risk("Bash", [:]) == .high)
    }

    @Test func aSubagentsCardSaysWhoAsks() throws {
        var p = try Self.object(Self.bash)
        p["agent_id"] = "a1"; p["agent_type"] = "Explore"
        let a = try #require(PermissionCard.attention(payload: p, sessionID: "s", id: "a"))
        #expect(a.request?.agentID == "a1" && a.request?.agentType == "Explore")
        #expect(a.detail?.hasSuffix("Asked by the Explore subagent.") == true)
    }

    @Test func anMCPToolCardShowsItsInput() throws {
        let a = try #require(PermissionCard.attention(payload: ["tool_name": "mcp__github__create_issue", "tool_input": ["title": "Bug", "repo": "x/y"]],
                                                      sessionID: "s", id: "a"))
        #expect(a.title == "Allow mcp__github__create_issue?")
        #expect(a.detail == #"{"repo":"x/y","title":"Bug"}"#)
    }

    // MARK: Answers

    @Test func answersAreClaudesDecisions() throws {
        let p = try Self.object(Self.bash)
        #expect(try Self.same(PermissionCard.answer(optionID: "allow", payload: p), #"{"permission":{"behavior":"allow"}}"#))
        #expect(try Self.same(PermissionCard.answer(optionID: "always", payload: p),
                              #"{"permission":{"behavior":"allow","updatedPermissions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"rm -rf node_modules"}],"behavior":"allow","destination":"localSettings"}]}}"#))
        #expect(try Self.same(PermissionCard.answer(optionID: "deny", payload: p),
                              #"{"permission":{"behavior":"deny","message":"The user denied this request from JoinerCode."}}"#))
        #expect(PermissionCard.answer(optionID: "s0", payload: p) == nil)
    }

    @Test func approvingAPlanSendsItsInputBack() throws {
        let p: [String: Any] = ["tool_name": "ExitPlanMode", "tool_input": ["plan": "1. Do it"]]
        let a = try #require(PermissionCard.attention(payload: p, sessionID: "s", id: "a"))
        #expect(a.title == "Approve the plan?" && a.detail == "1. Do it")
        #expect(try Self.same(PermissionCard.answer(optionID: "allow", payload: p), #"{"permission":{"behavior":"allow","updatedInput":{"plan":"1. Do it"}}}"#))
    }

    /// What the daemon writes is what `joiner hook` turns into Claude's output, byte for byte the
    /// shapes in the hooks reference.
    @Test func theShimPrintsClaudesShapeForEachAnswer() throws {
        let p = try Self.object(Self.bash)
        func printed(_ optionID: String) throws -> [String: Any] {
            let answered = try #require(PermissionCard.answer(optionID: optionID, payload: p))
            let line = try #require(HeldAnswer.line(answered))
            #expect(line.last == 0x0A)
            let answer = try #require((try JSONSerialization.jsonObject(with: line)) as? [String: Any])
            let out = try #require(HeldHook.stdout(event: "PermissionRequest", answer: answer))
            return try #require((try JSONSerialization.jsonObject(with: out)) as? [String: Any])
        }
        #expect(try Self.same(try printed("allow"), #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#))
        #expect(try Self.same(try printed("deny"), #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"The user denied this request from JoinerCode."}}}"#))
        let release = try #require(HeldAnswer.line(HeldAnswer.release))
        let obj = try #require((try JSONSerialization.jsonObject(with: release)) as? [String: Any])
        #expect(HeldHook.stdout(event: "PermissionRequest", answer: obj) == nil)
    }

    // MARK: Pieces

    @Test func diffPreviewsLeaveOutSharedLines() {
        #expect(DiffPreview.edit(old: "a\nb\nc", new: "a\nB\nc") == ["-b", "+B"])
        #expect(DiffPreview.edit(old: "", new: "x\ny") == ["+x", "+y"])
        #expect(DiffPreview.edit(old: "gone", new: "") == ["-gone"])
        #expect(DiffPreview.write(content: "") == [])
        #expect(DiffPreview.text([]) == nil)
        let long = DiffPreview.text([String(repeating: "x", count: 500)]) ?? ""
        #expect(long.count == 300 && long.hasSuffix("…"))
    }

    @Test func suggestionsReadAsWhatTheyDo() {
        #expect(PermissionSuggestions.summary([["type": "setMode", "mode": "acceptEdits", "destination": "session"]]) == "switch to acceptEdits mode for this session")
        #expect(PermissionSuggestions.summary([["type": "addRules", "rules": [["toolName": "WebFetch"]], "behavior": "allow", "destination": "userSettings"],
                                               ["type": "addDirectories", "directories": ["/tmp/x"], "destination": "session"]])
                == "allow WebFetch in your user settings; add /tmp/x as working folders for this session")
        #expect(PermissionSuggestions.summary(["junk", ["rules": []]]) == nil)
    }

    // MARK: MCP forms

    @Test func aOneFieldFormIsAnsweredFromTheCard() throws {
        let p = try Self.object(#"{"mcp_server_name":"deploy","message":"Which environment?","mode":"form","requested_schema":{"type":"object","properties":{"env":{"type":"string","enum":["staging","prod"]}}}}"#)
        let form = try #require(ElicitationCard(payload: p))
        let a = form.attention(payload: p, sessionID: "s", id: "a")
        #expect(a.kind == .question && a.title == "Which environment?" && !a.acceptsText)
        #expect(a.options.map(\.label) == ["staging", "prod", "Decline"])
        #expect(a.request?.mcpServer == "deploy" && a.request?.tool == nil)
        #expect(try Self.same(form.answer(optionID: "c1", text: nil), #"{"elicitation":{"action":"accept","content":{"env":"prod"}}}"#))
        #expect(try Self.same(form.answer(optionID: "decline", text: nil), #"{"elicitation":{"action":"decline"}}"#))
        #expect(form.answer(optionID: "c9", text: nil) == nil)

        let text = try Self.object(#"{"mcp_server_name":"issue-tracker","message":"Project key?","requested_schema":{"properties":{"project_key":{"type":"string","title":"Key"}}}}"#)
        let typed = try #require(ElicitationCard(payload: text))
        #expect(typed.attention(payload: text, sessionID: "s", id: "a").acceptsText)
        #expect(try Self.same(typed.answer(optionID: nil, text: "DOCS"), #"{"elicitation":{"action":"accept","content":{"project_key":"DOCS"}}}"#))

        let flag = try #require(ElicitationCard(payload: ["mcp_server_name": "m", "message": "Sure?", "requested_schema": ["properties": ["ok": ["type": "boolean"]]]]))
        #expect(try Self.same(flag.answer(optionID: "yes", text: nil), #"{"elicitation":{"action":"accept","content":{"ok":true}}}"#))
        let count = try #require(ElicitationCard(payload: ["mcp_server_name": "m", "message": "How many?", "requested_schema": ["properties": ["n": ["type": "integer"]]]]))
        #expect(try Self.same(count.answer(optionID: nil, text: " 3 "), #"{"elicitation":{"action":"accept","content":{"n":3}}}"#))
        #expect(count.answer(optionID: nil, text: "three") == nil)
    }

    @Test func otherFormsCanOnlyBeDeclinedFromTheCard() throws {
        let url = try Self.object(#"{"mcp_server_name":"auth","message":"Please authenticate","mode":"url","url":"https://auth.example.com/login"}"#)
        let form = try #require(ElicitationCard(payload: url))
        let a = form.attention(payload: url, sessionID: "s", id: "a")
        #expect(a.options.map(\.id) == ["decline"] && !a.acceptsText)
        #expect(a.detail?.contains("https://auth.example.com/login") == true && a.detail?.contains("terminal") == true)
        #expect(form.answer(optionID: nil, text: "x") == nil)

        let two = try #require(ElicitationCard(payload: ["mcp_server_name": "m", "message": "Login", "requested_schema": ["properties": ["user": ["type": "string"], "pass": ["type": "string"]]]]))
        #expect(two.field == nil)
        #expect(ElicitationCard(payload: ["message": "no server"]) == nil)
    }
}
