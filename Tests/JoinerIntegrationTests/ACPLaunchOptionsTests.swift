import Testing
import Foundation
import JoinerProtocol
import JoinerHarness
import JoinerDaemonKit
@testable import JoinerIntegration

/// What an ACP agent is told after `session/new` (`HarnessSessionLauncher.acpOptions`, section 4.3): the
/// JoinerCode MCP server only when nothing else hands it over, and the model and effort the agent takes.
@Suite struct ACPLaunchOptionsTests {
    let mcp = ["/usr/local/bin/joiner", "mcp", "--session", "s1"]

    func session(_ harness: HarnessID, model: String? = nil, effort: String? = nil) -> Session {
        var s = Session(projectID: "p", harnessID: harness, title: "t", cwd: "/tmp")
        s.model = model
        s.effort = effort
        return s
    }

    @Test func agyGetsTheServerUnlessItsPluginIsInstalled() {
        let without = HarnessSessionLauncher.acpOptions(manifest: BuiltinManifests.agy, session: session("agy"), mcpCommand: mcp, agyPluginInstalled: false)
        #expect(without.mcpServers.count == 1)
        #expect(without.mcpServers.first?.command == "/usr/local/bin/joiner")
        #expect(without.mcpServers.first?.args == ["mcp", "--session", "s1"])
        let with = HarnessSessionLauncher.acpOptions(manifest: BuiltinManifests.agy, session: session("agy"), mcpCommand: mcp, agyPluginInstalled: true)
        #expect(with.mcpServers.isEmpty)
    }

    @Test func openCodeGetsItsServerFromItsConfigDocument() {
        for manifest in [BuiltinManifests.opencode, BuiltinManifests.opencode2] {
            let o = HarnessSessionLauncher.acpOptions(manifest: manifest, session: session(manifest.id), mcpCommand: mcp, agyPluginInstalled: false)
            #expect(o.mcpServers.isEmpty, "\(manifest.id)")
        }
    }

    @Test func openCode2TakesItsModelFromTheConfigDocument() {
        let o = HarnessSessionLauncher.acpOptions(manifest: BuiltinManifests.opencode2, session: session("opencode2", model: "anthropic/claude-haiku-5-5", effort: "high"),
                                                  mcpCommand: mcp, agyPluginInstalled: false)
        #expect(o.model == nil)
        #expect(o.effort == nil)
    }

    @Test func agyGetsTheSessionsModelAndAnEffortItsIdDoesNotCarry() {
        let named = HarnessSessionLauncher.acpOptions(manifest: BuiltinManifests.agy, session: session("agy", model: "gemini-4-neon", effort: "high"),
                                                      mcpCommand: mcp, agyPluginInstalled: true)
        #expect(named.model == "gemini-4-neon")
        #expect(named.effort == "high")
        // The id already says "high": it is not sent again.
        let carried = HarnessSessionLauncher.acpOptions(manifest: BuiltinManifests.agy, session: session("agy", model: "gemini-4-neon-high", effort: "high"),
                                                        mcpCommand: mcp, agyPluginInstalled: true)
        #expect(carried.model == "gemini-4-neon-high")
        #expect(carried.effort == nil)
        let none = HarnessSessionLauncher.acpOptions(manifest: BuiltinManifests.agy, session: session("agy"), mcpCommand: mcp, agyPluginInstalled: true)
        #expect(none.model == nil && none.effort == nil)
    }
}
