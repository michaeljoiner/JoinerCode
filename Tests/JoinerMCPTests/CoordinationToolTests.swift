import Testing
import Foundation
@testable import JoinerMCP

struct CoordinationToolTests {
    @Test func workersDoNotSeeCoordinatorTools() {
        let worker = Set(ToolCatalog.visible(ToolCatalog.all, coordinator: false).map(\.name))
        let coordinator = Set(ToolCatalog.visible(ToolCatalog.all, coordinator: true).map(\.name))
        #expect(!worker.contains("agent_spawn") && !worker.contains("agent_stop"))
        #expect(coordinator.contains("agent_spawn") && coordinator.contains("agent_stop"))
        #expect(worker.contains("peers_list") && worker.contains("task_claim") && worker.contains("changes_list"))
        #expect(coordinator.subtracting(worker) == ToolCatalog.coordinatorOnlyToolNames)
    }

    @Test func toolsAreRegisteredOnceWithGroups() {
        let names = ToolCatalog.all.map(\.name)
        #expect(Set(names).count == names.count)
        for n in ["peers_list", "task_list", "task_get", "task_create", "task_claim", "task_update", "task_complete",
                  "claim_files", "release_files", "message_send", "inbox_read", "idea_propose",
                  "propose_instruction_edit", "agent_spawn", "agent_stop", "accounts_list"] {
            #expect(ToolCatalog.tool(named: n)?.group == .coordination, "\(n)")
        }
        for n in ["changes_list", "changes_diff", "pr_status", "pr_comments", "verify_recipe"] { #expect(ToolCatalog.tool(named: n)?.group == .workspace) }
        #expect(ToolCatalog.daemonHandledToolNames.count == 24)
    }

    @Test func taskArgumentsAsAgentsWriteThem() {
        let get = ToolArgumentAliases.apply(tool: "task_get", to: JSONValue.parse(Data(#"{"taskId":"52"}"#.utf8))!)
        #expect(get.objectValue?["id"] == .string("52"))
        for raw in ["inProgress", "in-progress", "doing", "In Progress"] {
            let up = ToolArgumentAliases.apply(tool: "task_update", to: .object(["id": .string("3"), "status": .string(raw)]))
            #expect(up.objectValue?["status"] == .string("in_progress"), "\(raw)")
        }
        let all = ToolArgumentAliases.apply(tool: "task_list", to: .object(["status": .string("all")]))
        #expect(all.objectValue?["status"] == .string("all"))
    }

    @Test func heavyJobArgumentsAsAgentsWriteThem() {
        // Both seen Nov 15: the label and the estimate were lost.
        let a = ToolArgumentAliases.apply(tool: "heavy_job_begin",
                                          to: JSONValue.parse(Data(#"{"description":"harness run","expectedMinutes":"3"}"#.utf8))!)
        #expect(a.objectValue?["label"] == .string("harness run"))
        #expect(a.objectValue?["expected_minutes"] == .int(3))
        #expect(a.objectValue?["description"] == nil)
        let def = ToolCatalog.tool(named: "heavy_job_begin")!
        #expect(SchemaValidator.validate(a, against: def.inputSchema) == nil)
        // A real label wins over an alias; with neither, the default stays.
        let both = ToolArgumentAliases.apply(tool: "heavy_job_begin", to: .object(["label": .string("x"), "title": .string("y")]))
        #expect(both.objectValue?["label"] == .string("x"))
        let none = ToolArgumentAliases.apply(tool: "heavy_job_begin", to: .object([:]))
        #expect(none.objectValue?["label"] == .string("manual heavy job"))
    }

    @Test func schemaRejectsBadSpawnEntries() {
        let def = ToolCatalog.tool(named: "idea_propose")!
        let good = JSONValue.parse(Data(#"{"title":"t","spawn":[{"harness":"claude","title":"a","prompt":"p"}]}"#.utf8))!
        let bad = JSONValue.parse(Data(#"{"title":"t","spawn":[{"harness":"claude"}]}"#.utf8))!
        #expect(SchemaValidator.validate(good, against: def.inputSchema) == nil)
        #expect(SchemaValidator.validate(bad, against: def.inputSchema) != nil)
    }
}
