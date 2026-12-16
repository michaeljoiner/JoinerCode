import Foundation
import Testing
import JoinerHarness
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

/// The hook gate for Xcode's MCP tools: device sessions and runs take a device lease, freed when the
/// session ends, or at the turn's end when the end call never comes.
@Suite struct XcodeGateTests {
    private func admission() -> AdmissionController {
        AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                            recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    }

    private func pre(_ tool: String, _ input: [String: Any] = [:]) throws -> String {
        try #require(XcodeMCP.heavyCommand(forTool: XcodeMCP.toolPrefix + tool, input: input))
    }

    @Test func deviceSessionTakesALeaseAndEndSessionFreesIt() async throws {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(200))
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: "xcrun simctl boot AAAA", onWait: { _ in }) == .allow)
        #expect(await gov.acquireHeavySlot(sessionID: "s2", command: try pre("DeviceInteractionStartSession"), onWait: { _ in }) == .allow)
        #expect(await adm.runningTickets.isEmpty)   // starting a session builds nothing
        // Two devices counted: a third boot is refused.
        let third = await gov.acquireHeavySlot(sessionID: "s3", command: "xcrun simctl boot CCCC", onWait: { _ in })
        if case .deny = third {} else { Issue.record("expected deny, got \(third)") }
        await gov.hookEnded(sessionID: "s2", event: "PostToolUse", toolName: XcodeMCP.toolPrefix + "DeviceInteractionEndSession")
        #expect(await adm.xcodeDeviceLeases(session: "s2").isEmpty)
        #expect(await gov.acquireHeavySlot(sessionID: "s3", command: "xcrun simctl boot CCCC", onWait: { _ in }) == .allow)
    }

    @Test func turnEndWithoutEndSessionFreesTheLease() async throws {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(200))
        let start = try pre("DeviceInteractionStartWorkspaceSession", ["deviceIdentifier": "DDDD"])
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: start, onWait: { _ in }) == .allow)
        #expect(await adm.lease(forDevice: "DDDD")?.holderSessionID == "s1")
        await gov.hookEnded(sessionID: "s1", event: "Stop", toolName: nil)
        #expect(await adm.leases.isEmpty)
    }

    @Test func failedStartFreesTheLease() async throws {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(200))
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: try pre("DeviceInteractionStartSession"), onWait: { _ in }) == .allow)
        #expect(await adm.leases.count == 1)
        await gov.hookEnded(sessionID: "s1", event: "PostToolUseFailure", toolName: XcodeMCP.toolPrefix + "DeviceInteractionStartSession")
        #expect(await adm.leases.isEmpty)
    }

    @Test func runProjectTakesTheBuildSlotAndALease() async throws {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(200))
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: try pre("RunProject"), onWait: { _ in }) == .allow)
        #expect(await adm.runningTickets.count == 1)
        #expect(await adm.xcodeDeviceLeases(session: "s1").count == 1)
        // Another agent's build waits for the slot.
        let waited = await gov.acquireHeavySlot(sessionID: "s2", command: try pre("BuildProject"), onWait: { _ in })
        guard case .deny(let why) = waited else { Issue.record("s2's build should be denied"); return }
        #expect(why.hasPrefix(SystemGovernor.queueBusyReason))
        await gov.hookEnded(sessionID: "s1", event: "PostToolUse", toolName: XcodeMCP.toolPrefix + "StopProject")
        #expect(await adm.xcodeDeviceLeases(session: "s1").isEmpty)
    }

    /// A gated call whose wait runs out is denied, not let through, and its retry keeps the place in line.
    @Test func waitThatRunsOutIsDeniedAndTheRetryKeepsItsPlace() async throws {
        let adm = admission()
        let gov = SystemGovernor(admission: adm, holdTimeout: .milliseconds(150))
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: "xcodebuild -scheme App build", onWait: { _ in }) == .allow)
        let denied = await gov.acquireHeavySlot(sessionID: "s2", command: "xcodebuild -scheme App test", onWait: { _ in })
        guard case .deny(let why) = denied else { Issue.record("expected deny, got \(denied)"); return }
        #expect(why.contains("is busy") && why.contains("place in line is kept") && why.contains("get a message")
                && why.contains("same command again"))
        #expect(await adm.queuedJobCount == 1)
        // s3 queues behind; s1 finishes; s2's retry is served before s3.
        let third = Task { await gov.acquireHeavySlot(sessionID: "s3", command: "gradle assembleDebug", onWait: { _ in }) }
        try await Task.sleep(for: .milliseconds(30))
        await gov.releaseHeavySlot(sessionID: "s1")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await gov.acquireHeavySlot(sessionID: "s2", command: "xcodebuild -scheme App test", onWait: { _ in }) == .allow)
        #expect(await adm.runningTickets.map(\.sessionID) == ["s2"])
        _ = await third.value
    }

    @Test func listingTargetsIsNotGated() {
        #expect(XcodeMCP.heavyCommand(forTool: XcodeMCP.toolPrefix + "DeviceInteractionStartSession",
                                      input: ["deviceIdentifier": ""]) == nil)
    }

    @Test func aBuildBundledWithCapturesIsTurnedBackOnceThenLetThrough() async {
        let gov = SystemGovernor(admission: admission(), holdTimeout: .milliseconds(200))
        let cmd = "./gradlew :app:assembleDebug && adb exec-out screencap -p > a.png"
        guard case .deny(let why) = await gov.acquireHeavySlot(sessionID: "s1", command: cmd, onWait: { _ in }) else {
            Issue.record("expected a deny"); return
        }
        #expect(why.contains("adb screencap"))
        #expect(await gov.acquireHeavySlot(sessionID: "s1", command: cmd, onWait: { _ in }) == .allow)
    }
}
