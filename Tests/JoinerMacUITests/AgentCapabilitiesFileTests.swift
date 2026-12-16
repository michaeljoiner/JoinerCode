import Foundation
import Testing
@testable import JoinerMacUI

/// `agent-capabilities.json` as the Mac app writes it: `JoinerHarness.CapabilitySettings`'s shape (only
/// what is off is stored) and the same ids as `HarnessCapabilities` (pinned in `CapabilityTests` too).
@Suite struct AgentCapabilitiesFileTests {
    static let pinnedKeys = ["joiner/joinerComputerUse", "joiner/nanoMCP", "claude/computerUse", "claude/chrome", "claude/backgroundTasks",
                             "codex/webSearch", "codex/memories", "codex/subagents", "pi/codeModeAndSearch"]

    @Test func idsMatchTheHarnessCatalog() {
        #expect(AgentCapability.all.map(\.key) == Self.pinnedKeys)
    }

    @Test func defaultsAndOverridesAreStoredMinimalistically() throws {
        var f = AgentCapabilitiesFile()
        let chrome = try #require(AgentCapability.all.first { $0.key == "claude/chrome" })
        let subagents = try #require(AgentCapability.all.first { $0.key == "codex/subagents" })
        #expect(chrome.defaultOn && f.isOn(chrome))
        #expect(!subagents.defaultOn && !f.isOn(subagents))
        #expect(AgentCapability.all.allSatisfy { f.isOn($0) == $0.defaultOn })

        f.set(chrome, on: false)
        f.set(subagents, on: true)
        #expect(!f.isOn(chrome) && f.isOn(subagents))
        let url = FileManager.default.temporaryDirectory.appending(path: "caps-\(UUID().uuidString).json")
        f.write(to: url)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: [String]]])
        #expect(json == ["off": ["claude": ["chrome"]], "on": ["codex": ["subagents"]]])
        let loaded = AgentCapabilitiesFile.load(from: url)
        #expect(!loaded.isOn(chrome) && loaded.isOn(subagents))

        f.set(chrome, on: true)
        f.set(subagents, on: false)
        #expect(f.off.isEmpty && f.on == nil)
    }

    /// The foreground fallback is stored only when on, so an older file reads as off.
    @Test func foregroundFallbackIsOffUnlessSet() throws {
        #expect(AgentCapabilitiesFile().foregroundFallback == nil)
        var f = AgentCapabilitiesFile()
        f.foregroundFallback = true
        let url = FileManager.default.temporaryDirectory.appending(path: "caps-\(UUID().uuidString).json")
        f.write(to: url)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["foregroundFallback"] as? Bool == true)
        #expect(AgentCapabilitiesFile.load(from: url).foregroundFallback == true)
    }

    @Test func copyHasNoEmDashes() {
        #expect(AgentCapability.all.allSatisfy { !$0.title.contains("\u{2014}") && !$0.subtitle.contains("\u{2014}") })
    }
}
