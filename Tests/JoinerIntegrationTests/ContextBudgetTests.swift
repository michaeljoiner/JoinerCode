import Foundation
import Testing
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness
@testable import JoinerMCP
@testable import JoinerIntegration

private struct NoBackend: ToolBackend {
    func call(name: String, argumentsJSON: String) async -> ToolCallResult { .text("") }
}

/// What JoinerCode itself adds to the first request of every agent, against `Tests/Fixtures/context-budget.json`.
/// Each byte here is read again on every request of every agent. Over budget: shorten the text, or, when the
/// growth is worth it, raise the number in that file in the same change so the cost shows up in review.
@Suite struct ContextBudgetTests {
    static let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/context-budget.json")

    /// UTF-8 bytes per part. About four bytes make a token.
    static func measure() -> [String: Int] {
        func session(_ role: SessionRole) -> Session {
            Session(id: "s", projectID: "p", harnessID: "claude", title: "t", cwd: "/tmp", role: role)
        }
        func schema(_ t: ToolDefinition) -> Int {
            JSONValue.object(["name": .string(t.name), "description": .string(t.description), "input_schema": t.inputSchema]).jsonString.utf8.count
        }
        let tools = ToolCatalog.session(tools: ToolKind.allCases, coordinator: false)
        let full = MCPServer(backend: NoBackend(), tools: tools, profile: .full).listedTools
        let core = MCPServer(backend: NoBackend(), tools: tools, profile: .core).listedTools
        func instructions(_ p: ToolProfile) -> Int {
            ToolGuide.instructions(profile: p, tools: tools, skills: SkillPack.relevant(to: tools), host: .assumeAll).utf8.count
        }
        let host = BuildHost(name: "mini", hostname: "mini.local")
        let shared = HarnessSessionLauncher.systemPromptHint
        return [
            "worker system prompt": (shared + HarnessSessionLauncher.buildHostHint(project: nil, hosts: [host])
                                     + CoordinationPrompts.suffix(for: session(.worker), scout: true)).utf8.count,
            "coordinator system prompt": (shared + CoordinationPrompts.suffix(for: session(.coordinator))).utf8.count,
            "scout agent definition": (SessionIntegration.scoutAgentsJSON(model: "sonnet") ?? "").utf8.count,
            "MCP instructions, full profile": instructions(.full),
            "MCP instructions, core profile": instructions(.core),
            // Claude Code loads only these two up front; the others are listed by name.
            "tools always loaded, full profile": full.filter { [ToolGuide.helpName, ToolGuide.batchName].contains($0.name) }.map(schema).reduce(0, +),
            "deferred tool names, full profile": full.map { "mcp__joiner__\($0.name)\n".utf8.count }.reduce(0, +),
            "tools listed, core profile": core.map(schema).reduce(0, +),
            "skill names and descriptions": SkillPack.all.map { "- joinercode:\($0.name): \($0.description)\n".utf8.count }.reduce(0, +),
        ]
    }

    @Test func whatJoinerCodeAddsStaysInBudget() throws {
        let now = Self.measure()
        let budget = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: Self.file))
        for k in now.keys.sorted() { print("context budget: \(k): \(now[k] ?? 0) of \(budget[k] ?? 0) bytes") }
        #expect(Set(now.keys) == Set(budget.keys), "context-budget.json lists other parts than the test measures")
        for (part, limit) in budget {
            let size = now[part] ?? 0
            #expect(size <= limit, "\(part) is \(size) bytes, \(size - limit) over its budget. Shorten it, or raise it in Tests/Fixtures/context-budget.json.")
            // A budget far above the real size protects nothing.
            #expect(limit <= size + max(200, size / 10), "\(part) shrank to \(size) bytes: lower its budget of \(limit).")
        }
    }
}
