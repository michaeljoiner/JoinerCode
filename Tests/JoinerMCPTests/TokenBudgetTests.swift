import Foundation
import Testing
@testable import JoinerMCP
import JoinerProtocol

/// What a tool list costs a model. Harnesses turn MCP tools into API tool definitions that carry
/// name, description and input schema (title and annotations stay in the client), so "model" bytes
/// count only those. Tokens are estimated at 4 characters each.
enum CatalogCost {
    static func modelBytes(_ tools: [ToolDefinition]) -> Int {
        tools.reduce(0) { sum, t in
            sum + JSONValue.object(["name": .string(t.name), "description": .string(t.description),
                                    "input_schema": t.inputSchema]).jsonString.utf8.count
        }
    }
    static func wireBytes(_ tools: [ToolDefinition]) -> Int {
        JSONValue.object(["tools": .array(tools.map(\.mcpJSON))]).jsonString.utf8.count
    }
    static func tokens(_ bytes: Int) -> Int { (bytes + 3) / 4 }

    static func report(_ label: String, _ tools: [ToolDefinition]) -> String {
        let m = modelBytes(tools), w = wireBytes(tools)
        return "\(label): \(tools.count) tools, model \(m) B (~\(tokens(m)) tok), wire \(w) B (~\(tokens(w)) tok)"
    }
}

@Suite struct TokenBudgetTests {
    @Test func printCosts() async {
        var lines = [CatalogCost.report("all", ToolCatalog.all)]
        for g in ToolGroup.allCases {
            let ts = ToolCatalog.all.filter { $0.group == g }
            if !ts.isEmpty { lines.append(CatalogCost.report("  \(g.rawValue)", ts)) }
        }
        for (label, kinds) in [("web project", [ToolKind.browser]), ("iOS project", [.iosSimulator]),
                               ("no toggles", [])] as [(String, [ToolKind])] {
            let tools = ToolCatalog.session(tools: kinds, coordinator: false)
            lines.append(CatalogCost.report("\(label), full", MCPServer(backend: FakeBackend(), tools: tools, profile: .full).listedTools))
            lines.append(CatalogCost.report("\(label), core", MCPServer(backend: FakeBackend(), tools: tools, profile: .core).listedTools))
        }
        let index = await MCPServer(backend: FakeBackend(), profile: .core).help(.object([:]))
        if case .text(let t)? = index.content.first { lines.append("joiner_help index: \(t.utf8.count) B (~\(CatalogCost.tokens(t.utf8.count)) tok)") }
        let skills = SkillPack.all.map { "\($0.name): \($0.markdown.utf8.count) B" }.joined(separator: ", ")
        lines.append("skills: " + skills)
        print(lines.joined(separator: "\n"))
        #expect(ToolCatalog.all.count > 0)
    }
}

private func rpc(_ id: Int, _ method: String, _ params: JSONValue = .object([:])) -> Data {
    JSONValue.object(["jsonrpc": .string("2.0"), "id": .int(id), "method": .string(method), "params": params]).encoded()
}

private func call(_ s: MCPServer, _ name: String, _ args: [String: JSONValue] = [:]) async -> (text: String, isError: Bool, error: String?) {
    let r = await s.handle(rpc(1, "tools/call", .object(["name": .string(name), "arguments": .object(args)]))).flatMap(JSONValue.parse)
    let text = r?["result"]?["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: "\n") ?? ""
    return (text, r?["result"]?["isError"] == .bool(true), r?["error"]?["message"]?.stringValue)
}

private func listed(_ s: MCPServer) async -> [String] {
    let r = await s.handle(rpc(1, "tools/list")).flatMap(JSONValue.parse)
    return r?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
}

@Suite struct ProgressiveDisclosureTests {
    @Test func coreProfileIsSmall() {
        let core = MCPServer(backend: FakeBackend(), profile: .core).listedTools
        let full = MCPServer(backend: FakeBackend(), profile: .full).listedTools
        print(CatalogCost.report("core profile (all groups on)", core))
        print(CatalogCost.report("full profile", full))
        #expect(core.count < 45)
        #expect(CatalogCost.tokens(CatalogCost.modelBytes(core)) < 8000)
        #expect(CatalogCost.modelBytes(core) * 2 < CatalogCost.modelBytes(full))
        for n in ToolGuide.coreToolNames { #expect(ToolCatalog.tool(named: n) != nil, "\(n)") }
    }

    @Test func helpIndexSearchToolAndSkill() async {
        let s = MCPServer(backend: FakeBackend(), profile: .core)
        let index = await call(s, "joiner_help")
        #expect(index.text.contains("[ios]") && index.text.contains("sim_fold*") && index.text.contains("joiner-ios-simulator"))
        #expect(!index.text.contains("sim_boot*"))   // core tools are already listed
        let q = await call(s, "joiner_help", ["query": .string("deep link")])
        #expect(q.text.contains("sim_open_url(") || q.text.contains("emu_open_url("))
        let t = await call(s, "joiner_help", ["tool": .string("sim_boot")])
        #expect(t.text.hasPrefix("sim_boot(udid: string, keep?: array, mode?: auto|slim|stock)"))
        let sk = await call(s, "joiner_help", ["skill": .string("browser")])
        #expect(sk.text.hasPrefix("---\nname: joiner-browser"))
        let bad = await call(s, "joiner_help", ["tool": .string("sim_bot")])
        #expect(bad.isError && bad.text.contains("sim_boot"))
    }

    @Test func loadingAGroupGrowsTheListAndNotifies() async {
        let s = MCPServer(backend: FakeBackend(), profile: .core)
        #expect(!(await listed(s)).contains("browser_eval"))
        let r = await call(s, "joiner_help", ["group": .string("browser"), "load": .bool(true)])
        #expect(r.text.contains("Loaded"))
        #expect(await listed(s).contains("browser_eval"))
        let notes = s.drainNotifications().compactMap { JSONValue.parse($0)?["method"]?.stringValue }
        #expect(notes == ["notifications/tools/list_changed"])
        _ = await call(s, "joiner_help", ["group": .string("browser"), "load": .bool(true)])
        #expect(s.drainNotifications().isEmpty)
        let initR = await s.handle(rpc(1, "initialize")).flatMap(JSONValue.parse)
        #expect(initR?["result"]?["capabilities"]?["tools"]?["listChanged"] == .bool(true))
    }

    @Test func joinerCallRunsUnlistedToolsWithValidation() async {
        let b = FakeBackend()
        let s = MCPServer(backend: b, profile: .core)
        let ok = await call(s, "joiner_call", ["tool": .string("sim_fold"), "arguments": .object(["pose": .string("open")])])
        #expect(!ok.isError && ok.text == "ok:sim_fold")
        let bad = await call(s, "joiner_call", ["tool": .string("sim_open_url"), "arguments": .object([:])])
        #expect(bad.isError && bad.text.contains("Expected sim_open_url(url: string"))
        let unknown = await call(s, "joiner_call", ["tool": .string("sim_screnshot")])
        #expect(unknown.isError && unknown.text.contains("sim_screenshot"))
        #expect(b.calls.withLock { $0.map(\.0) } == ["sim_fold"])
        // Full profile has no joiner_call.
        let full = await call(MCPServer(backend: b, profile: .full), "joiner_call", ["tool": .string("sim_list")])
        #expect(full.error != nil)
    }

    @Test func errorsTeachRecovery() async {
        let s = MCPServer(backend: FakeBackend(), tools: ToolCatalog.filtered(for: [.browser]))
        let hidden = await call(s, "sim_list")
        #expect(hidden.error?.contains("not enabled for this session") == true)
        let typo = await call(s, "browser_snapsht")
        #expect(typo.error?.contains("Did you mean browser_snapshot") == true)
        let noHost = MCPServer(backend: FakeBackend(), tools: ToolCatalog.session(tools: nil, coordinator: false, host: HostCapabilities(androidSDK: false)),
                               host: HostCapabilities(androidSDK: false))
        #expect(await call(noHost, "emu_list").error?.contains("Android SDK") == true)
    }

    @Test func skillsAsResourcesAndPrompts() async {
        let s = MCPServer(backend: FakeBackend())
        let res = await s.handle(rpc(1, "resources/list")).flatMap(JSONValue.parse)
        let uris = res?["result"]?["resources"]?.arrayValue?.compactMap { $0["uri"]?.stringValue } ?? []
        #expect(uris.contains("joiner://skill/joiner-testflight"))
        let read = await s.handle(rpc(2, "resources/read", .object(["uri": .string("joiner://skill/joiner-testflight")]))).flatMap(JSONValue.parse)
        #expect(read?["result"]?["contents"]?.arrayValue?.first?["text"]?.stringValue?.contains("asc_testflight_add") == true)
        let missing = await s.handle(rpc(3, "resources/read", .object(["uri": .string("joiner://nope")]))).flatMap(JSONValue.parse)
        #expect(missing?["error"] != nil)
        let prompts = await s.handle(rpc(4, "prompts/list")).flatMap(JSONValue.parse)
        #expect((prompts?["result"]?["prompts"]?.arrayValue?.count ?? 0) == SkillPack.all.count)
        let p = await s.handle(rpc(5, "prompts/get", .object(["name": .string("joiner-teamwork")]))).flatMap(JSONValue.parse)
        #expect(p?["result"]?["messages"]?.arrayValue?.first?["content"]?["text"]?.stringValue?.contains("peers_list") == true)
    }

    @Test func instructionsAreShortAndNameTheGuide() async {
        let r = await MCPServer(backend: FakeBackend(), profile: .core).handle(rpc(1, "initialize")).flatMap(JSONValue.parse)
        let text = r?["result"]?["instructions"]?.stringValue ?? ""
        #expect(text.contains("joiner_help") && text.contains("joiner_call") && text.contains("system_status"))
        #expect(text.count < 1500)   // Claude Code cuts server instructions at 4,096 characters
    }

    @Test func alwaysLoadMeta() async {
        let r = await MCPServer(backend: FakeBackend()).handle(rpc(1, "tools/list")).flatMap(JSONValue.parse)
        let tools = r?["result"]?["tools"]?.arrayValue ?? []
        let help = tools.first { $0["name"]?.stringValue == "joiner_help" }
        #expect(help?["_meta"]?["anthropic/alwaysLoad"] == .bool(true))
        let boot = tools.first { $0["name"]?.stringValue == "sim_boot" }
        #expect(boot?["_meta"]?["antigravity/alwaysLoad"] == .bool(true) && boot?["_meta"]?["anthropic/alwaysLoad"] == nil)
        #expect(tools.first { $0["name"]?.stringValue == "sim_fold" }?["_meta"] == nil)
    }
}

@Suite struct SkillPackTests {
    @Test func skillsFollowTheStandard() {
        let params = ToolCatalog.all.flatMap { $0.inputSchema["properties"]?.objectValue?.keys.map { $0 } ?? [] }
        let toolNames = Set(ToolCatalog.all.map(\.name) + ["joiner_help", "joiner_call"] + params)
        for s in SkillPack.all {
            #expect(Skill.isValidName(s.name), "\(s.name)")
            #expect(s.description.count <= 1024 && s.description.count > 80, "\(s.name)")
            #expect(s.markdown.hasPrefix("---\nname: \(s.name)\ndescription: \""))
            #expect(!s.markdown.contains("\u{2014}"), "\(s.name) has an em dash")
            #expect(s.markdown.split(separator: "\n").count < 120, "\(s.name) is long")
            // Every backticked snake_case word must be a real tool or parameter, so skills never teach a dead name.
            let words = s.body.split(separator: "`").enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
            for w in words where w.range(of: #"^[a-z]+_[a-z_]+$"#, options: .regularExpression) != nil {
                #expect(toolNames.contains(w) || ["heavy_job", "close_all"].contains(w), "\(s.name) mentions \(w)")
            }
        }
        #expect(!Skill.isValidName("Bad_Name") && !Skill.isValidName("-x") && !Skill.isValidName("a--b"))
        #expect(Skill.yamlQuoted("say \"hi\"") == #""say \"hi\"""#)
    }

    @Test func relevantSkillsFollowTools() {
        let browserOnly = SkillPack.relevant(to: ToolCatalog.filtered(for: [.browser])).map(\.name)
        #expect(browserOnly.contains("joiner-browser") && browserOnly.contains("joiner-basics"))
        #expect(!browserOnly.contains("joiner-ios-simulator") && !browserOnly.contains("joiner-testflight"))
    }

    @Test func hostDetection() {
        let present: Set<String> = ["/Applications/Xcode-27.1.app/Contents/Developer/usr/bin/simctl", "/sdk/platform-tools/adb"]
        let h = HostCapabilities.detect(environment: ["ANDROID_HOME": "/sdk", "PATH": "/nowhere"], home: "/h",
                                        exists: { present.contains($0) }, listApplications: { ["Xcode-27.1.app", "Safari.app"] })
        #expect(h.xcode && h.androidSDK && !h.chrome && !h.maestro)
        #expect(h.unavailableGroups.isEmpty)
        #expect(h.summary.contains("Chrome") && h.summary.contains("Maestro"))
        let none = HostCapabilities.detect(environment: ["PATH": ""], home: "/h", exists: { _ in false }, listApplications: { [] })
        #expect(none.unavailableGroups == [.iosSimulator, .xcode, .android, .mobile])
        #expect(HostCapabilities.detect(environment: ["JOINER_HOST_DETECT": "0"]) == .assumeAll)
        let tools = ToolCatalog.session(tools: nil, coordinator: false, host: none)
        #expect(!tools.contains { $0.group == .android || $0.group == .iosSimulator } && tools.contains { $0.name == "browser_open" })
    }
}
