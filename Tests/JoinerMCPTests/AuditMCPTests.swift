import Foundation
import Synchronization
import Testing
@testable import JoinerMCP
import JoinerProtocol

// Audit fixes (Nov 9): request framing and limits, result caps, schema checks, private arguments,
// read-only retries.

private func call(_ id: Int, _ name: String, _ args: [String: JSONValue]) -> Data {
    JSONValue.object(["jsonrpc": .string("2.0"), "id": .int(id), "method": .string("tools/call"),
                      "params": .object(["name": .string(name), "arguments": .object(args)])]).encoded()
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

private final class LongBackend: ToolBackend {
    let size: Int
    init(size: Int) { self.size = size }
    func call(name: String, argumentsJSON: String) async -> ToolCallResult { .text(String(repeating: "r", count: size)) }
}

@Suite struct AuditFramerTests {
    @Test func anOversizedLineIsDroppedAndTheNextOneStillFrames() {
        var f = LineFramer(maxLineBytes: 10)
        #expect(f.append(Data("{\"a\":1}\n0123456789ABCDEF".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}"])
        #expect(f.takeDropped() == 1)
        // The rest of the long line is thrown away up to its newline, without growing the buffer.
        #expect(f.append(Data(String(repeating: "z", count: 1000).utf8)).isEmpty)
        #expect(f.takeDropped() == 0)
        let next = f.append(Data("zz\n{\"b\":2}\n".utf8))
        #expect(next.map { String(decoding: $0, as: UTF8.self) } == ["{\"b\":2}"])
        #expect(f.takeDropped() == 0)
        // A long line that arrives whole is dropped too.
        #expect(f.append(Data("0123456789AB\n{}\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{}"])
        #expect(f.takeDropped() == 1)
        // Mid-discard at EOF: nothing half-read is handed on.
        #expect(f.append(Data(String(repeating: "q", count: 50).utf8)).isEmpty)
        #expect(f.finish() == nil)
        #expect(f.append(Data("{}\n".utf8)).count == 1)
    }

    @Test func serveAnswersATooLargeMessageWithAnErrorAndCarriesOn() async {
        let s = MCPServer(backend: FakeBackend())
        var wire = Data(String(repeating: "x", count: MCPServer.maxMessageBytes + 10).utf8)
        wire.append(0x0A)
        wire.append(JSONValue.object(["jsonrpc": .string("2.0"), "id": .int(5), "method": .string("ping")]).encoded())
        wire.append(0x0A)
        let (stream, cont) = AsyncStream<Data>.makeStream()
        let out = Mutex<[JSONValue]>([])
        let task = Task { await s.serve(input: stream) { d in if let v = JSONValue.parse(d) { out.withLock { $0.append(v) } } } }
        var i = 0
        while i < wire.count { let end = min(wire.count, i + 65_536); cont.yield(wire[i..<end]); i = end }
        cont.finish()
        await task.value
        let msgs = out.withLock { $0 }
        #expect(msgs.contains { $0["error"]?["code"]?.intValue == MCPError.invalidRequest })
        #expect(msgs.contains { $0["id"]?.intValue == 5 && $0["result"] != nil })
    }

    @Test func finishedCallsAreNotKeptForTheProcessLifetime() async {
        let s = MCPServer(backend: FakeBackend())
        let (stream, cont) = AsyncStream<Data>.makeStream()
        let out = Mutex<Int>(0)
        let task = Task { await s.serve(input: stream) { _ in out.withLock { $0 += 1 } } }
        for id in 1...20 { var d = call(id, "sim_list", [:]); d.append(0x0A); cont.yield(d) }
        cont.finish()
        await task.value
        #expect(out.withLock { $0 } >= 20)
        #expect(s.runningCallCount == 0)
    }
}

@Suite struct AuditResultLimitTests {
    @Test func longTextIsCutWithANote() {
        let limit = 1000
        let r = ToolCallResult(ok: true, content: [.text(String(repeating: "a", count: 600)), .image(base64: "AAAA", mimeType: "image/png"),
                                                    .text(String(repeating: "b", count: 600)), .text("tail")])
        let c = MCPServer.capped(r, limit: limit)
        guard case .text(let first) = c.content[0], case .text(let second) = c.content[2], case .text(let third) = c.content[3] else {
            Issue.record("blocks changed shape"); return
        }
        #expect(first.count == 600)
        #expect(c.content[1] == r.content[1])
        // The 400 bytes left keep 30% of the head and 70% of the tail, with a note in the middle.
        #expect(second.hasPrefix(String(repeating: "b", count: 120) + "\n[Truncated: omitted 200 middle bytes of 600 total"))
        #expect(second.hasSuffix("]\n" + String(repeating: "b", count: 280)))
        #expect(third.hasPrefix("[Truncated: 4 bytes omitted"))
        // Small results pass untouched, and a cut never splits a UTF-8 sequence into garbage.
        #expect(MCPServer.capped(.text("ok"), limit: limit) == .text("ok"))
        let emoji = MCPServer.capped(.text(String(repeating: "é", count: 10)), limit: 5)
        guard case .text(let e) = emoji.content[0] else { Issue.record("no text"); return }
        #expect(e.contains("[Truncated") && e.hasSuffix("é") && !e.contains("\u{FFFD}"))
    }

    @Test func aHugeBackendResultReachesTheAgentCapped() async {
        let s = MCPServer(backend: LongBackend(size: MCPServer.maxResultTextBytes * 3))
        let r = await s.handle(call(1, "sim_list", [:])).flatMap(JSONValue.parse)
        let text = r?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.utf8.count < MCPServer.maxResultTextBytes + 500)
        #expect(text.contains("[Truncated"))
    }

    @Test func privateArgumentsNeverReachTheDaemonFromAnAgent() async {
        let backend = FakeBackend()
        let s = MCPServer(backend: backend)
        _ = await s.handle(call(1, "browser_tabs", ["_viewer": .bool(true), "action": .string("list")]))
        let sent = backend.calls.withLock { $0.last?.1 } ?? ""
        #expect(!sent.contains("_viewer") && sent.contains("list"))
        #expect(MCPServer.withoutPrivateArguments(.object(["a": .int(1)])) == .object(["a": .int(1)]))
    }
}

@Suite struct AuditSchemaTests {
    let schema: JSONValue = JSONValue.parse("""
    {"type":"object","properties":{"n":{"type":"integer","enum":[1,2,3]},"s":{"type":"string","enum":["a","b"]},
    "x":{"type":"number"}},"required":["n"]}
    """) ?? .null

    @Test func enumComparesNumbersByValue() {
        #expect(SchemaValidator.validate(.object(["n": .double(2.0)]), against: schema) == nil)
        #expect(SchemaValidator.validate(.object(["n": .int(2)]), against: schema) == nil)
        #expect(SchemaValidator.validate(.object(["n": .double(2.5)]), against: schema) != nil)
        // "2" is a string, not the number 2.
        #expect(SchemaValidator.validate(.object(["n": .string("2")]), against: schema) != nil)
        #expect(SchemaValidator.validate(.object(["n": .int(1), "s": .string("c")]), against: schema) != nil)
        #expect(SchemaValidator.validate(.object(["n": .int(1), "s": .string("a"), "x": .int(3)]), against: schema) == nil)
    }

    @Test func nullCountsAsMissing() {
        #expect(SchemaValidator.validate(.object(["n": .null]), against: schema)?.contains("missing required") == true)
        #expect(SchemaValidator.validate(.object(["n": .int(1), "s": .null]), against: schema) == nil)
    }

    @Test func browserReadToolsAreAnnotatedReadOnly() {
        #expect(ToolCatalog.tool(named: "browser_console")?.annotations.readOnly == true)
        #expect(ToolCatalog.tool(named: "browser_network")?.annotations.readOnly == true)
        #expect(ToolCatalog.tool(named: "browser_eval")?.annotations.readOnly == false)
    }

    @Test func allowOriginSaysTheUserApproves() {
        let open = ToolCatalog.tool(named: "browser_open")
        let desc = open?.inputSchema["properties"]?["allow_origin"]?["description"]?.stringValue ?? ""
        #expect(desc.contains("user must approve"))
    }
}

@Suite struct AuditSocketBackendTests {
    @Test func anUnreachableDaemonIsRetryableAndReportsWhy() {
        let missing = NSTemporaryDirectory() + "jc-gone-\(UUID().uuidString.prefix(8)).sock"   // short: sun_path holds 104 bytes
        let r = SocketToolBackend.attempt(path: missing, lines: [], requestID: "r", timeout: 1, cancel: nil)
        #expect(r.retryable && !r.result.ok)
        #expect(!SocketToolBackend.roundTrip(path: missing, lines: [], requestID: "r", timeout: 1, cancel: nil).ok)
    }

    /// A server that closes right after accepting stands in for a daemon restart: a read-only tool is
    /// sent twice, a mutating one once.
    @Test func onlyReadOnlyToolsAreSentAgain() async throws {
        let path = NSTemporaryDirectory() + "jc-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(path) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in for (i, b) in bytes.enumerated() { raw[i] = b }; raw[bytes.count] = 0 }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        #expect(bound == 0 && listen(fd, 8) == 0)
        let accepted = Counter()
        // Exactly the three connections the test expects, then the thread ends.
        let server = Thread {
            for _ in 0..<3 {
                let c = accept(fd, nil, nil)
                if c < 0 { return }
                accepted.bump()
                close(c)
            }
        }
        server.start()
        let backend = SocketToolBackend(socketURL: URL(fileURLWithPath: path), sessionID: "S1")
        let ro = await backend.call(name: "sim_list", argumentsJSON: "{}")
        #expect(!ro.ok)
        #expect(accepted.value == 2)
        let mut = await backend.call(name: "sim_boot", argumentsJSON: "{}")
        #expect(!mut.ok)
        #expect(accepted.value == 3)
    }
}

/// Arguments the tool router accepts must be in the catalog, or agents can't discover them.
@Suite struct AuditRouterArgumentTests {
    func props(_ name: String) -> [String: JSONValue] {
        ToolCatalog.tool(named: name)?.inputSchema["properties"]?.objectValue ?? [:]
    }

    @Test func slicedWaitToolsTakeAWaitIdAndSaySo() {
        for name in ["xcode_build", "xcode_test", "perf_trace", "flow_run", "store_capture", "app_preview_make", "testflight_ship"] {
            #expect(props(name)["waitId"] != nil, "\(name)")
            let desc = ToolCatalog.tool(named: name)?.description ?? ""
            #expect(desc.contains("queued") && desc.contains("waitId") && desc.contains("message"), "\(name)")
        }
        #expect(props("sim_list")["waitId"] == nil)
    }

    @Test func storeChecksTakeTheBuiltApp() {
        #expect(props("store_preflight")["appPath"] != nil)
        #expect(props("store_upload")["appPath"] != nil)
    }

    @Test func holderCheckedDeviceToolsTakeForce() {
        for name in ToolCatalog.holderCheckedTools {
            #expect(ToolCatalog.tool(named: name) != nil, "\(name) is not in the catalog")
            #expect(props(name)["force"]?["type"]?.stringValue == "boolean", "\(name)")
        }
        for name in ["sim_shutdown", "emu_shutdown", "ui_tap", "xcode_test", "store_capture", "sim_install"] {
            #expect(ToolCatalog.holderCheckedTools.contains(name), "\(name)")
        }
        // Booting, listing and the frame and preview tools (device class ids, not running devices) have no holder check.
        for name in ["sim_boot", "emu_boot", "sim_list", "emu_list", "store_frame", "app_preview_make", "sim_erase"] {
            #expect(props(name)["force"] == nil, "\(name)")
        }
    }

    @Test func xcodeTestDefaultsToYourOwnSimulator() {
        let dest = props("xcode_test")["destination"]?["description"]?.stringValue ?? ""
        #expect(dest.contains("your own simulator") && !dest.contains("the booted simulator"))
        #expect(props("xcode_test")["udid"] != nil)
    }

    @Test func noEmDashesInTheNewText() {
        for t in ToolCatalog.all { #expect(!t.mcpJSON.jsonString.contains("\u{2014}"), "\(t.name)") }
        #expect(!SkillPack.all.map(\.body).joined().contains("\u{2014}"))
    }
}
