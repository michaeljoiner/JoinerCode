import Foundation
import Testing
import JoinerAppDev
import JoinerMCP
@testable import JoinerIntegration

/// The merged cross-platform tools (ui_tap, ui_tree, app_logs, device_appearance) and their old names.
@Suite struct MergedToolsTests {
    @Test func platformFollowsTheDevice() {
        #expect(JoinerToolRouter.platform(forDevice: "03F30000-0000-4000-8000-000000000001") == .ios)
        #expect(JoinerToolRouter.platform(forDevice: "emulator-5554") == .android)
        #expect(JoinerToolRouter.platform(forDevice: "127.0.0.1:5555") == .android)
    }

    @Test func oldNamesAreGone() async {
        let (router, _, _) = makeRouter(handler: simHandler)
        for old in ["sim_tap", "emu_tap", "sim_describe_ui", "emu_describe_ui", "sim_logs", "emu_logcat", "sim_set_appearance", "emu_dark_mode"] {
            #expect(ToolCatalog.tool(named: old) == nil, "\(old)")
            let r = await router.call(sessionID: "s", name: old, argumentsJSON: "{}")
            #expect(!r.ok, "\(old)")
        }
    }

    @Test func uiTapAtPointInfersIOS() async {
        let (router, _, runner) = makeRouter(handler: simHandler)
        let r = await router.call(sessionID: "s", name: "ui_tap", argumentsJSON: #"{"x":10,"y":20}"#)
        #expect(r.ok, "\(text(r))")
        #expect(text(r).contains("Tapped (10, 20) points"))
        #expect(runner.calls.contains { $0.executable == "axe" && $0.arguments.starts(with: ["tap", "-x", "10", "-y", "20"]) })
    }

    @Test func deviceAppearanceOnSimulator() async {
        let (router, _, runner) = makeRouter(handler: simHandler)
        let r = await router.call(sessionID: "s", name: "device_appearance", argumentsJSON: #"{"appearance":"dark"}"#)
        #expect(r.ok, "\(text(r))")
        #expect(runner.calls.contains { $0.arguments.contains("appearance") && $0.arguments.contains("dark") && $0.arguments.contains("AAAA") })
    }

    @Test func appLogsNeedsTargetUnlessRaw() async {
        let (router, _, _) = makeRouter(handler: simHandler)
        let r = await router.call(sessionID: "s", name: "app_logs", argumentsJSON: "{}")
        #expect(!r.ok && text(r).contains("raw true"))
        let raw = await router.call(sessionID: "s", name: "app_logs", argumentsJSON: #"{"raw":true}"#)
        #expect(raw.ok, "\(text(raw))")
    }

    @Test func simListCarriesStructuredResult() async throws {
        let (router, _, _) = makeRouter(handler: simHandler)
        let r = await router.call(sessionID: "s", name: "sim_list", argumentsJSON: #"{"bootedOnly":true}"#)
        let parsed = ToolCallResult.fromContentJSON(r.contentJSON, ok: r.ok)
        let sims = try #require(parsed.structured?["simulators"]?.arrayValue)
        #expect(sims.count == 1 && sims[0]["udid"]?.stringValue == "AAAA" && sims[0]["runtime"]?.stringValue == "iOS 26.0")
    }
}
