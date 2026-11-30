import Foundation
import Testing
import JoinerProtocol
@testable import JoinerMCP

@Suite struct SimCLITests {
    @Test func bootWithModeAndKeep() throws {
        let c = try SimCLI.parse(["boot", "UDID-1", "--mode", "stock", "--keep", "push, storekit"]).get()
        #expect(c.tool == "sim_boot" && c.udid == "UDID-1")
        #expect(c.arguments == ["udid": .string("UDID-1"), "mode": .string("stock"), "keep": .array([.string("push"), .string("storekit")])])
    }

    @Test func shutdownAndMode() throws {
        #expect(try SimCLI.parse(["shutdown", "U"]).get().tool == "sim_shutdown")
        #expect(try SimCLI.parse(["mode", "U", "--mode", "slim"]).get().arguments["mode"] == .string("slim"))
    }

    @Test func badInputIsRefused() {
        #expect((try? SimCLI.parse([]).get()) == nil)
        #expect((try? SimCLI.parse(["boot"]).get()) == nil)
        #expect((try? SimCLI.parse(["boot", "U", "--mode", "fast"]).get()) == nil)
        #expect((try? SimCLI.parse(["shutdown", "U", "--mode", "slim"]).get()) == nil)
        #expect((try? SimCLI.parse(["boot", "U", "V"]).get()) == nil)
    }

    @Test func foldTakesAPoseAnAngleOrStatus() throws {
        let open = try SimCLI.parse(["fold", "U", "open"]).get()
        #expect(open.tool == "sim_fold" && open.udid == "U")
        #expect(open.arguments == ["udid": .string("U"), "pose": .string("open")])
        #expect(try SimCLI.parse(["fold", "U", "half-open"]).get().arguments["pose"] == .string("half_open"))
        #expect(try SimCLI.parse(["fold", "U", "Toggle"]).get().arguments["pose"] == .string("toggle"))
        let angled = try SimCLI.parse(["fold", "U", "half-open", "--angle", "120"]).get()
        #expect(angled.arguments == ["udid": .string("U"), "pose": .string("half_open"), "hinge_degrees": .double(120)])
        #expect(try SimCLI.parse(["fold", "U", "--angle", "45"]).get().arguments["hinge_degrees"] == .double(45))
        #expect(try SimCLI.parse(["fold", "U", "--status"]).get().arguments == ["udid": .string("U")])
    }

    @Test func badFoldInputIsRefused() {
        #expect((try? SimCLI.parse(["fold"]).get()) == nil)
        #expect((try? SimCLI.parse(["fold", "U"]).get()) == nil)                       // nothing to do
        #expect((try? SimCLI.parse(["fold", "U", "ajar"]).get()) == nil)
        #expect((try? SimCLI.parse(["fold", "U", "open", "closed"]).get()) == nil)
        #expect((try? SimCLI.parse(["fold", "U", "--angle", "wide"]).get()) == nil)
        #expect((try? SimCLI.parse(["fold", "U", "open", "--status"]).get()) == nil)
        #expect(SimCLI.usage.contains("joiner sim fold <udid> closed|half-open|open|toggle [--angle 1-179]"))
        #expect(SimCLI.usage.contains("joiner sim fold <udid> --status"))
    }

    @Test func foldPrintsThePose() {
        #expect(SimCLI.foldLine(udid: "U", structured: .object(["pose": .string("half_open"), "state": .string("unfolded")])) == "U half_open")
        #expect(SimCLI.foldLine(udid: "U", structured: .object(["state": .string("folded")])) == "U closed")
        #expect(SimCLI.foldLine(udid: "U", structured: .object(["state": .string("unfolded")])) == "U open")
        #expect(SimCLI.foldLine(udid: "U", structured: nil) == "U unknown")
    }

    @Test func modeComesFromTheReport() {
        let report = #"{"simulators":[{"udid":"U","name":"Mow-Duo","mode":"slim"},{"udid":"V","name":"x","mode":"stock"}]}"#
        #expect(SimCLI.mode(of: "U", inReport: report) == "slim")
        #expect(SimCLI.mode(of: "W", inReport: report) == nil)
    }
}

@Suite struct AlwaysOnSimToolsTests {
    @Test func everyWorkerGetsTheSimulatorBasicsButNotTheRestOfTheGroup() {
        for kinds in [[ToolKind](), [.browser], [.androidEmulator]] {
            let names = Set(ToolCatalog.session(tools: kinds, coordinator: false).map(\.name))
            #expect(ToolCatalog.alwaysOnSimTools.isSubset(of: names), "\(kinds)")
            #expect(!names.contains("sim_install") && !names.contains("sim_screenshot"))
        }
        let ios = ToolCatalog.session(tools: [.iosSimulator], coordinator: false).map(\.name)
        #expect(Set(ios).count == ios.count)   // no duplicates when the group is on
    }

    @Test func coordinatorsStayWithout() {
        let names = Set(ToolCatalog.session(tools: [], coordinator: true).map(\.name))
        #expect(names.isDisjoint(with: ToolCatalog.alwaysOnSimTools))
    }

    @Test func theIOSSkillStillNeedsTheGroup() {
        let tools = ToolCatalog.session(tools: [.browser], coordinator: false)
        #expect(!SkillPack.relevant(to: tools).contains { $0.name == SkillPack.iosSimulator.name })
        let ios = ToolCatalog.session(tools: [.iosSimulator], coordinator: false)
        #expect(SkillPack.relevant(to: ios).contains { $0.name == SkillPack.iosSimulator.name })
    }

    @Test func simBootTellsAgentsAboutScriptsAndStock() throws {
        let d = try #require(ToolCatalog.tool(named: "sim_boot")).description
        #expect(d.contains("joiner sim boot") && d.contains("sim_mode with mode stock") && d.count < 600)
    }

    @Test func agentsLearnTheDuoHingeWithoutAsking() throws {
        let fold = try #require(ToolCatalog.tool(named: "sim_fold"))
        #expect(fold.description.contains("headless") && fold.description.contains("half_open") && fold.description.contains("joiner sim fold"))
        let props = fold.inputSchema["properties"]
        #expect(props?["pose"] != nil && props?["hinge_degrees"] != nil)
        let shot = try #require(ToolCatalog.tool(named: "sim_screenshot"))
        #expect(shot.inputSchema["properties"]?["screen"]?["enum"] == .array(["auto", "inner", "outer"].map(JSONValue.string)))
        #expect(SkillPack.iosSimulator.body.contains("joiner sim fold <udid> open") && SkillPack.iosSimulator.body.contains("sim_fold"))
    }
}
