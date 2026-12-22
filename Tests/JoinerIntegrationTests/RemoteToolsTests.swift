import Foundation
import Testing
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
@testable import JoinerDaemonKit
@testable import JoinerIntegration
@testable import JoinerMCP

/// The parts of remote simulators and moves that need no other computer.
@Suite struct RemoteToolsTests {
    @Test func onlyTheOwnerMovesAnAgent() async {
        let r = JoinerToolRouter(admission: AdmissionController(), monitor: ResourceMonitor())
        let out = await r.call(sessionID: "worker", name: "agent_move", argumentsJSON: #"{"action":"move","session":"x","host":"mini"}"#)
        #expect(!out.ok && out.contentJSON.contains("Only the owner can move an agent"))
        #expect(ToolCatalog.tool(named: "agent_move") == nil, "agents never see it")
    }

    @Test func onlyScreenToolsGoToAnotherMac() {
        for t in RemoteSimRouting.tools where t != "sim_home" { #expect(ToolCatalog.tool(named: t) != nil, "\(t)") }
        for t in ["sim_record_start", "sim_mode", "xcode_test", "flow_run", "perf_trace"] { #expect(!RemoteSimRouting.tools.contains(t)) }
    }

    @Test func theCommandLineReadsMoves() throws {
        let m = try RemoteCLI.parse(["move", "abc", "mini", "--now"]).get()
        #expect(m == .move(arguments: ["action": .string("move"), "session": .string("abc"), "host": .string("mini"), "now": .bool(true)], opens: false))
        #expect(try RemoteCLI.parse(["resume", "m1"]).get() == .move(arguments: ["action": .string("resume"), "move": .string("m1")], opens: true))
        #expect(throws: (any Error).self) { try RemoteCLI.parse(["move", "abc"]).get() }
    }
}
