import Foundation
import Testing
import JoinerAppDev
import JoinerMCP
import JoinerProtocol
@testable import JoinerIntegration

private let axeJSON = """
[{"type":"Application","AXLabel":"Demo","frame":{"x":0,"y":0,"width":400,"height":800},"children":[
 {"type":"Button","AXLabel":"Sign in","AXUniqueId":"sign_in","frame":{"x":20,"y":200,"width":360,"height":50},"enabled":true,"children":[]}]}]
"""

@Suite struct AppDevExtraToolsTests {
    let handler: ToolsFakeRunner.Handler = { spec in
        if spec.arguments.contains("list") { return CommandResult(out: simListJSON) }
        if spec.executable == "axe", spec.arguments.first == "describe-ui" { return CommandResult(out: axeJSON) }
        return CommandResult(out: "")
    }

    @Test func uiTreeThenTapByRefUsesStoredSnapshot() async {
        let (router, _, runner) = makeRouter(handler: handler)
        let tree = await router.call(sessionID: "s", name: "ui_tree", argumentsJSON: #"{"platform":"ios","device":"AAAA"}"#)
        #expect(tree.ok && text(tree).contains("- Button \"Sign in\" [id=sign_in] [ref=e1] (20,200,360,50)"))
        let tap = await router.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"platform":"ios","device":"AAAA","ref":"e1"}"#)
        #expect(tap.ok)
        let last = runner.calls.last { $0.arguments.first == "tap" }
        #expect(last?.executable == "axe" && last?.arguments.prefix(5) == ["tap", "-x", "200", "-y", "225"])
        #expect(text(tap).contains("Nothing changed on screen."))
        let stale = await router.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"platform":"ios","device":"AAAA","ref":"e9"}"#)
        #expect(!stale.ok && text(stale).contains("ui_tree"))
        let noSnap = await router.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"platform":"ios","device":"ZZZZ","ref":"e1"}"#)
        #expect(!noSnap.ok)
    }

    @Test func uiAssertAndWaitReportLabelsOnFailure() async {
        let (router, _, _) = makeRouter(handler: handler)
        let ok = await router.call(sessionID: "s", name: "ui_assert", argumentsJSON: #"{"platform":"ios","device":"A","label":"Sign in"}"#)
        #expect(ok.ok && text(ok).hasPrefix("PASS"))
        let bad = await router.call(sessionID: "s", name: "ui_assert", argumentsJSON: #"{"platform":"ios","device":"A","label":"Nope"}"#)
        #expect(!bad.ok && text(bad).contains("\"Sign in\""))
        let wait = await router.call(sessionID: "s", name: "ui_wait_for", argumentsJSON: #"{"platform":"ios","device":"A","label":"Nope","timeout_s":0.5}"#)
        #expect(!wait.ok && text(wait).contains("did not appear"))
    }

    @Test func sessionEndShutsDownSimulatorsItBooted() async {
        let (router, admission, runner) = makeRouter(handler: simHandler)
        _ = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"BBBB"}"#)
        #expect(runner.calls.contains { $0.arguments == ["simctl", "bootstatus", "BBBB", "-b"] })
        #expect(await admission.leases.count == 1)
        await router.sessionEnded("s1")
        #expect(runner.calls.contains { $0.arguments == ["simctl", "shutdown", "BBBB"] })
        #expect(await admission.leases.isEmpty)
    }

    @Test func flowRunExplainsMissingMaestroWithoutRunningIt() async {
        let (router, _, runner) = makeRouter(handler: { _ in CommandResult(exitCode: 127, out: "") })
        let r = await router.call(sessionID: "s", name: "flow_run", argumentsJSON: #"{"platform":"ios","file":"x.yaml"}"#)
        #expect(!r.ok && text(r).contains("get.maestro.mobile.dev"))
        #expect(!runner.calls.contains { $0.arguments.contains("test") })
    }

    @Test func flowWriteValidatesAndSaves() async throws {
        let dir = NSTemporaryDirectory() + "proj-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let (router, _, _) = makeRouter()
        let bad = await router.call(sessionID: "s", name: "flow_write", argumentsJSON: "{\"name\":\"a\",\"yaml\":\"- launchApp\",\"project\":\"\(dir)\"}")
        #expect(!bad.ok)
        let good = await router.call(sessionID: "s", name: "flow_write", argumentsJSON: "{\"name\":\"a\",\"yaml\":\"appId: x\\n---\\n- launchApp\\n\",\"project\":\"\(dir)\"}")
        #expect(good.ok && FileManager.default.fileExists(atPath: dir + "/.maestro/a.yaml"))
        let again = await router.call(sessionID: "s", name: "flow_write", argumentsJSON: "{\"name\":\"a\",\"yaml\":\"appId: x\\n---\\n- launchApp\\n\",\"project\":\"\(dir)\"}")
        #expect(!again.ok)
        let evil = await router.call(sessionID: "s", name: "flow_write", argumentsJSON: "{\"name\":\"../a\",\"yaml\":\"x\"}")
        #expect(!evil.ok)
    }

    @Test func simCloneNeedsShutdownSource() async {
        let (router, _, _) = makeRouter(handler: simHandler)
        let r = await router.call(sessionID: "s", name: "sim_clone", argumentsJSON: #"{"source_udid":"AAAA","name":"c"}"#)
        #expect(!r.ok && text(r).contains("shut down"))
    }

    @Test func storeFrameWritesExactSize() async throws {
        let dir = NSTemporaryDirectory() + "sf-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try makePNG(width: 1206, height: 2622).write(to: URL(fileURLWithPath: dir + "/a.png"))
        let (router, _, _) = makeRouter()
        let r = await router.call(sessionID: "s", name: "store_frame",
                                  argumentsJSON: "{\"input\":\"\(dir)/a.png\",\"caption\":\"Hello\",\"background_hex\":\"#222222\",\"device\":\"iphone-6.9\"}")
        #expect(r.ok && text(r).contains("1320x2868"))
        let data = try Data(contentsOf: URL(fileURLWithPath: dir + "/framed/a.png"))
        #expect(ImageTools.pixelSize(data)?.w == 1320 && ImageTools.pixelSize(data)?.h == 2868)
    }

    @Test func catalogHasEveryDispatchedTool() {
        let names = ["ui_tree", "ui_tap", "ui_type", "ui_wait_for", "ui_assert", "emu_snapshot", "emu_animations", "sim_clone", "sim_erase", "sim_golden",
                     "flow_list", "flow_run", "flow_write", "app_logs", "crash_list", "crash_read", "perf_trace", "store_capture", "store_frame", "app_preview_make"]
        for n in names { #expect(ToolCatalog.tool(named: n) != nil, "\(n)") }
    }
}
