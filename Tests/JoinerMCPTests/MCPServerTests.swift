import Foundation
import Synchronization
import Testing
@testable import JoinerMCP
import JoinerProtocol

final class FakeBackend: ToolBackend {
    let calls = Mutex<[(String, String)]>([])
    func call(name: String, argumentsJSON: String) async -> ToolCallResult {
        calls.withLock { $0.append((name, argumentsJSON)) }
        switch name {
        case "sim_screenshot": return .init(ok: true, content: [.text("shot"), .image(base64: "AAAA", mimeType: "image/png")])
        case "sim_boot": return .failure("no lease")
        case "sim_list":
            return .fromContentJSON(#"[{"type":"text","text":"udid | name","_meta":{"joiner/structured":{"simulators":[{"udid":"U1","name":"iPhone 17","state":"Booted"}]}}}]"#, ok: true)
        case "emu_list":
            return .fromContentJSON(#"[{"type":"text","text":"AVDs","_meta":{"joiner/structured":{"avds":["P"],"running":[{"serial":"emulator-5554","state":"device","emulator":true}]}}}]"#, ok: true)
        default: return .text("ok:\(name)")
        }
    }
}

private func req(_ id: Int, _ method: String, _ params: JSONValue? = nil) -> Data {
    var o: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .int(id), "method": .string(method)]
    if let params { o["params"] = params }
    return JSONValue.object(o).encoded()
}

private func send(_ server: MCPServer, _ data: Data) async -> JSONValue? {
    await server.handle(data).flatMap(JSONValue.parse)
}

@Suite struct MCPServerTests {
    @Test func initializeNegotiates() async {
        let s = MCPServer(backend: FakeBackend())
        let r = await send(s, req(1, "initialize", .object(["protocolVersion": .string("2025-03-26")])))
        #expect(r?["result"]?["protocolVersion"]?.stringValue == "2025-03-26")
        #expect(r?["result"]?["capabilities"]?["tools"] != nil)
        #expect(r?["result"]?["serverInfo"]?["name"]?.stringValue == "joiner")
        let s2 = MCPServer(backend: FakeBackend())
        let r2 = await send(s2, req(1, "initialize", .object(["protocolVersion": .string("1999-01-01")])))
        #expect(r2?["result"]?["protocolVersion"]?.stringValue == MCPServer.latestProtocolVersion)
    }

    @Test func notificationsGetNoReply() async {
        let s = MCPServer(backend: FakeBackend())
        let n = JSONValue.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]).encoded()
        #expect(await s.handle(n) == nil)
    }

    @Test func pingAndUnknownMethod() async {
        let s = MCPServer(backend: FakeBackend())
        #expect(await send(s, req(1, "ping"))?["result"] != nil)
        let r = await send(s, req(2, "sampling/createMessage"))
        #expect(r?["error"]?["code"]?.intValue == MCPError.methodNotFound)
        #expect(r?["id"]?.intValue == 2)
    }

    @Test func parseErrorAndBadRequest() async {
        let s = MCPServer(backend: FakeBackend())
        let r = await send(s, Data("{nope".utf8))
        #expect(r?["error"]?["code"]?.intValue == MCPError.parseError)
        let r2 = await send(s, Data("{\"jsonrpc\":\"2.0\",\"id\":3}".utf8))
        #expect(r2?["error"]?["code"]?.intValue == MCPError.invalidRequest)
    }

    @Test func toolsListPaging() async {
        let s = MCPServer(backend: FakeBackend(), pageSize: 20)
        var names: [String] = []
        var cursor: String?
        var pages = 0
        repeat {
            let params: JSONValue = cursor.map { .object(["cursor": .string($0)]) } ?? .object([:])
            let r = await send(s, req(1, "tools/list", params))
            names += r?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
            cursor = r?["result"]?["nextCursor"]?.stringValue
            pages += 1
        } while cursor != nil && pages < 20
        #expect(names == ["joiner_help"] + ToolCatalog.all.map(\.name))
        #expect(pages == (ToolCatalog.all.count + 1 + 19) / 20)
        let bad = await send(s, req(1, "tools/list", .object(["cursor": .string("garbage")])))
        #expect(bad?["error"]?["code"]?.intValue == MCPError.invalidParams)
    }

    @Test func callTextAndImage() async {
        let b = FakeBackend()
        let s = MCPServer(backend: b)
        let r = await send(s, req(1, "tools/call", .object(["name": .string("sim_screenshot"), "arguments": .object(["fullSize": .bool(true)])])))
        let content = r?["result"]?["content"]?.arrayValue
        #expect(content?.count == 2)
        #expect(content?[0]["type"]?.stringValue == "text")
        #expect(content?[1]["type"]?.stringValue == "image")
        #expect(content?[1]["mimeType"]?.stringValue == "image/png")
        #expect(r?["result"]?["isError"] == .bool(false))
        #expect(b.calls.withLock { $0.first?.1 } == "{\"fullSize\":true}")
    }

    @Test func toolFailureIsError() async {
        let s = MCPServer(backend: FakeBackend())
        let r = await send(s, req(1, "tools/call", .object(["name": .string("sim_boot"), "arguments": .object(["udid": .string("X")])])))
        #expect(r?["result"]?["isError"] == .bool(true))
        #expect(r?["error"] == nil)
    }

    @Test func unknownToolAndMissingName() async {
        let s = MCPServer(backend: FakeBackend())
        let r = await send(s, req(1, "tools/call", .object(["name": .string("nope")])))
        #expect(r?["error"]?["code"]?.intValue == MCPError.invalidParams)
        let r2 = await send(s, req(2, "tools/call", .object([:])))
        #expect(r2?["error"]?["code"]?.intValue == MCPError.invalidParams)
    }

    @Test func invalidArgumentsNeverReachBackend() async {
        let b = FakeBackend()
        let s = MCPServer(backend: b)
        let r = await send(s, req(1, "tools/call", .object(["name": .string("sim_boot"), "arguments": .object([:])])))
        #expect(r?["result"]?["isError"] == .bool(true))
        #expect(r?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("udid") == true)
        let r2 = await send(s, req(2, "tools/call", .object(["name": .string("asc_listing_update"), "arguments": .object(["appId": .string("1"), "locale": .string("en-US")])])))
        #expect(r2?["result"]?["isError"] == .bool(true))
        #expect(b.calls.withLock { $0.isEmpty })
    }

    @Test func filteredServerHidesTools() async {
        let tools = ToolCatalog.filtered(for: [.browser])
        let s = MCPServer(backend: FakeBackend(), tools: tools)
        let r = await send(s, req(1, "tools/call", .object(["name": .string("sim_list")])))
        #expect(r?["error"] != nil)
    }

    @Test func serveHandlesPartialChunksAndLargeMessages() async {
        let s = MCPServer(backend: FakeBackend())
        let big = String(repeating: "x", count: 3_000_000)
        var wire = Data()
        wire.append(req(1, "ping")); wire.append(0x0A)
        wire.append(req(2, "tools/call", .object(["name": .string("browser_eval"), "arguments": .object(["expression": .string(big)])]))); wire.append(0x0A)
        wire.append(req(3, "ping")) // no trailing newline: flushed at EOF
        let (stream, cont) = AsyncStream<Data>.makeStream()
        let out = Mutex<[Data]>([])
        let task = Task { await s.serve(input: stream) { d in out.withLock { $0.append(d) } } }
        var i = 0
        while i < wire.count {
            let end = min(wire.count, i + 7919)
            cont.yield(wire[i..<end]); i = end
        }
        cont.finish()
        await task.value
        let ids = out.withLock { $0.compactMap { JSONValue.parse($0)?["id"]?.intValue } }
        #expect(Set(ids) == [1, 2, 3])
        #expect(out.withLock { $0.allSatisfy { !$0.contains(0x0A) } })
    }
}

@Suite struct FramerTests {
    @Test func framesAcrossChunks() {
        var f = LineFramer()
        #expect(f.append(Data("{\"a\":".utf8)).isEmpty)
        let lines = f.append(Data("1}\r\n\n{\"b\":2}\n{\"c".utf8))
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}", "{\"b\":2}"])
        #expect(f.append(Data("\":3}\n".utf8)).count == 1)
        #expect(f.finish() == nil)
    }
}

@Suite struct SchemaTests {
    let schema: JSONValue = JSONValue.parse("""
    {"type":"object","properties":{"a":{"type":"string"},"n":{"type":"integer"},"e":{"type":"string","enum":["x","y"]},
    "l":{"type":"array","items":{"type":"string"}},"b":{"type":"boolean"}},"required":["a"]}
    """)!

    @Test func accepts() {
        let v = JSONValue.parse(#"{"a":"s","n":3,"e":"x","l":["q"],"b":true}"#)!
        #expect(SchemaValidator.validate(v, against: schema) == nil)
    }
    @Test func rejects() {
        for bad in [#"{}"#, #"{"a":1}"#, #"{"a":"s","n":1.5}"#, #"{"a":"s","e":"z"}"#, #"{"a":"s","l":[1]}"#, #"{"a":"s","b":"yes"}"#] {
            #expect(SchemaValidator.validate(JSONValue.parse(bad)!, against: schema) != nil, "\(bad)")
        }
    }
}

@Suite struct CatalogTests {
    @Test func sanity() {
        let names = ToolCatalog.all.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(names.count >= 60)
        for t in ToolCatalog.all {
            #expect(t.inputSchema["type"]?.stringValue == "object", "\(t.name)")
            #expect(JSONValue.parse(t.inputSchema.jsonString) == t.inputSchema)
            #expect(!t.description.isEmpty && t.description.count < 600, "\(t.name) \(t.description.count)")
            #expect(!t.description.contains("\u{2014}"), "\(t.name)")
            #expect(t.timeoutSeconds > 0)
            for req in t.inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
                #expect(t.inputSchema["properties"]?[req] != nil, "\(t.name).\(req)")
            }
            #expect(!(t.annotations.readOnly && t.annotations.destructive))
        }
    }

    @Test func expectedToolsExist() {
        for n in ["system_status", "wait_for_resources", "heavy_job_begin", "heavy_job_end", "sim_screenshot", "sim_status_bar",
                  "app_logs", "device_appearance", "ui_tap", "ui_tree", "xcode_build", "browser_snapshot", "browser_wait_for", "asc_listing_update", "listing_preview",
                  "notify_user", "ask_user", "page_save"] {
            #expect(ToolCatalog.tool(named: n) != nil, "\(n)")
        }
        #expect(ToolCatalog.tool(named: "asc_listing_update")?.annotations.destructive == true)
        #expect(ToolCatalog.tool(named: "system_status")?.annotations.readOnly == true)
    }

    @Test func filtering() {
        let none = Set(ToolCatalog.filtered(for: []).map(\.group))
        #expect(none == [.system, .joiner, .coordination, .workspace])   // always-on groups
        let browser = ToolCatalog.filtered(for: [.browser]).map(\.name)
        #expect(browser.contains("browser_open") && !browser.contains("sim_list") && browser.contains("notify_user"))
        #expect(ToolCatalog.filtered(for: ToolKind.allCases).count == ToolCatalog.all.count)
    }
}

@Suite struct SocketBackendTests {
    /// Tiny fake daemon on a temp unix socket.
    @Test func roundTripThroughSocket() async throws {
        let path = "/tmp/jmcp-\(UUID().uuidString.prefix(8)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in for (i, b) in path.utf8.enumerated() { raw[i] = b } }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        #expect(bound == 0)
        listen(listener, 1)
        defer { close(listener); unlink(path) }
        DispatchQueue.global().async {
            let c = accept(listener, nil, nil)
            var framer = LineFramer(); var buf = [UInt8](repeating: 0, count: 65536)
            var seen: [CommandEnvelope] = []
            while seen.count < 2 {
                let n = read(c, &buf, buf.count); if n <= 0 { break }
                for l in framer.append(Data(buf[0..<n])) { if let e = try? JoinerWire.decoder.decode(CommandEnvelope.self, from: l) { seen.append(e) } }
            }
            guard let call = seen.last else { close(c); return }
            var out = (try? JoinerWire.line(ServerEvent.welcome(wireVersion: 1, daemonVersion: "t"))) ?? Data()
            out.append((try? JoinerWire.line(ServerEvent.toolResult(requestID: "other", ok: true, contentJSON: "[]"))) ?? Data())
            let content = #"[{"type":"text","text":"hi"},{"type":"image","data":"QQ==","mimeType":"image/jpeg"}]"#
            out.append((try? JoinerWire.line(ServerEvent.toolResult(requestID: call.requestID, ok: true, contentJSON: content))) ?? Data())
            _ = out.withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
            close(c)
        }
        let backend = SocketToolBackend(socketURL: URL(fileURLWithPath: path), sessionID: "S1")
        let r = await backend.call(name: "system_status", argumentsJSON: "{}")
        #expect(r.ok)
        #expect(r.content == [.text("hi"), .image(base64: "QQ==", mimeType: "image/jpeg")])
    }

    @Test func daemonDown() async {
        let backend = SocketToolBackend(socketURL: URL(fileURLWithPath: "/tmp/definitely-missing.sock"), sessionID: nil)
        let r = await backend.call(name: "system_status", argumentsJSON: "{}")
        #expect(!r.ok)
    }

    @Test func timeoutExtendsForWaits() {
        let cat = Dictionary(uniqueKeysWithValues: ToolCatalog.all.map { ($0.name, $0) })
        #expect(SocketToolBackend.timeout(for: "xcode_build", argumentsJSON: "{}", catalog: cat) >= 1800)
        #expect(SocketToolBackend.timeout(for: "sim_list", argumentsJSON: #"{"timeoutSeconds":500}"#, catalog: cat) == 560)
    }
}

@Suite struct MergedToolTests {
    @Test func oldNamesAreRemoved() async {
        let s = MCPServer(backend: FakeBackend())
        let listed = Set(s.listedTools.map(\.name))
        for old in ["sim_tap", "emu_tap", "sim_describe_ui", "emu_describe_ui", "sim_logs", "emu_logcat", "sim_set_appearance", "emu_dark_mode"] {
            #expect(!listed.contains(old), "\(old)")
            #expect(ToolCatalog.tool(named: old) == nil, "\(old)")
            let r = await send(s, req(1, "tools/call", .object(["name": .string(old), "arguments": .object([:])])))
            #expect(r?["error"] != nil, "\(old)")
        }
        let index = await send(s, req(3, "tools/call", .object(["name": .string("joiner_help"), "arguments": .object([:])])))
        let text = index?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(!text.contains("sim_tap") && !text.contains("emu_logcat"))
    }

    @Test func structuredContentAndOutputSchema() async {
        let s = MCPServer(backend: FakeBackend())
        let r = await send(s, req(1, "tools/call", .object(["name": .string("sim_list"), "arguments": .object([:])])))
        #expect(r?["result"]?["structuredContent"]?["simulators"]?.arrayValue?.first?["udid"]?.stringValue == "U1")
        #expect(r?["result"]?["content"]?.arrayValue?.first?["_meta"] == nil)   // the carrier never reaches the client
        let list = ToolCatalog.tool(named: "sim_list")?.mcpJSON
        #expect(list?["outputSchema"]?["required"]?.arrayValue == [.string("simulators")])
        #expect(ToolCatalog.tool(named: "emu_list")?.outputSchema != nil)
        #expect(ToolCatalog.tool(named: "asc_builds")?.outputSchema != nil)
        let shot = ToolCatalog.tool(named: "sim_screenshot")?.mcpJSON
        #expect(shot?["_meta"]?["anthropic/maxResultSizeChars"]?.intValue == 2_000_000)
    }

    @Test func listedMetaKeepsSizeHintsWithAlwaysLoad() async {
        let s = MCPServer(backend: FakeBackend(), pageSize: 500)
        let r = await send(s, req(1, "tools/list"))
        let tools = r?["result"]?["tools"]?.arrayValue ?? []
        let tree = tools.first { $0["name"]?.stringValue == "ui_tree" }
        #expect(tree?["_meta"]?["antigravity/alwaysLoad"] == .bool(true))
        #expect(tree?["_meta"]?["anthropic/maxResultSizeChars"]?.intValue == 200_000)
    }

    @Test func helpIndexShowsBootedDevices() async {
        let s = MCPServer(backend: FakeBackend())
        let r = await send(s, req(1, "tools/call", .object(["name": .string("joiner_help"), "arguments": .object([:])])))
        let text = r?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("Booted now: iPhone 17 U1 (ios); emulator-5554 (android)."))
        let web = MCPServer(backend: FakeBackend(), tools: ToolCatalog.filtered(for: [.browser]))
        let w = await send(web, req(2, "tools/call", .object(["name": .string("joiner_help"), "arguments": .object([:])])))
        let wt = w?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(!wt.contains("Booted now"), "\(wt.suffix(300))")
    }

    @Test func mobileToolsInferPlatform() {
        for name in ["ui_tree", "ui_tap", "app_logs", "device_appearance", "crash_list", "flow_run"] {
            let req = ToolCatalog.tool(named: name)?.inputSchema["required"]?.arrayValue ?? []
            #expect(!req.contains(.string("platform")), "\(name)")
        }
    }
}

@Suite struct AntigravityPluginTests {
    @Test func installStatusRemove() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-\(UUID().uuidString)")
        #expect(!AntigravityPlugin.isInstalled(pluginsRoot: root))
        let dir = try AntigravityPlugin.install(joinerCLIPath: "/Apps/J.app/Contents/Helpers/joiner", pluginsRoot: root)
        #expect(AntigravityPlugin.isInstalled(pluginsRoot: root))
        let mcp = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: "mcp_config.json"))) as? [String: Any])
        let server = try #require((mcp["mcpServers"] as? [String: Any])?["joiner"] as? [String: Any])
        #expect(server["command"] as? String == "/Apps/J.app/Contents/Helpers/joiner")
        #expect(server["args"] as? [String] == ["mcp"])
        for s in SkillPack.all { #expect(FileManager.default.fileExists(atPath: dir.appending(path: "skills/\(s.name)/SKILL.md").path)) }
        try AntigravityPlugin.remove(pluginsRoot: root)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func neverTouchesSomeoneElsesPlugin() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-\(UUID().uuidString)")
        let dir = AntigravityPlugin.directory(pluginsRoot: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"name":"other"}"#.utf8).write(to: dir.appending(path: "plugin.json"))
        #expect(throws: (any Error).self) { try AntigravityPlugin.install(joinerCLIPath: "/j", pluginsRoot: root) }
        try AntigravityPlugin.remove(pluginsRoot: root)
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "plugin.json").path))
    }
}

@Suite struct V2StructuredOutputTests {
    @Test func listToolsDeclareOutputSchemas() {
        for n in ["browser_tabs", "peers_list", "task_list"] {
            #expect(ToolCatalog.tool(named: n)?.outputSchema != nil, "\(n)")
        }
        let snap = ToolCatalog.tool(named: "browser_snapshot")
        #expect(snap?.inputSchema["properties"]?["detail"] != nil)
    }
}
