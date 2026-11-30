import Testing
import Foundation
import JoinerProtocol
@testable import JoinerGateway

/// The phones start a project coordinator with the same `newSession` command the Mac's launcher
/// sends (see `NewAgentLauncher.start` and the iPhone's `NewSessionRequest.phoneCoordinator`).
/// These pin its wire shape, which the Android app matches, and that the gateway lets it through.
@Suite struct PhoneCoordinatorStartTests {
    private let request = NewSessionRequest(projectID: "p1", harnessID: "claude", accountID: "a1", title: "Coordinator",
                                            initialPrompt: "Plan the release", tools: [], useWorktree: false,
                                            role: .coordinator, model: "opus", effort: "low")

    @Test func encodesAsTheSpecSays() throws {
        let env = CommandEnvelope(requestID: "r1", command: .newSession(request))
        let json = String(decoding: try JoinerWire.encoder.encode(env), as: UTF8.self)
        #expect(json == #"{"command":{"newSession":{"_0":{"accountID":"a1","effort":"low","harnessID":"claude","#
            + #""initialPrompt":"Plan the release","model":"opus","projectID":"p1","role":"coordinator","#
            + #""title":"Coordinator","tools":[],"useWorktree":false}}},"requestID":"r1"}"#)
    }

    /// Android leaves out nil fields; the minimal coordinator request still decodes with its role.
    @Test func minimalPhoneRequestDecodes() throws {
        let line = #"{"command":{"newSession":{"_0":{"harnessID":"claude","projectID":"p1","role":"coordinator","#
            + #""title":"Coordinator","tools":[],"useWorktree":false}}},"requestID":"r2"}"#
        let env = try JoinerWire.decoder.decode(CommandEnvelope.self, from: Data(line.utf8))
        guard case .newSession(let r) = env.command else { Issue.record("wrong case"); return }
        #expect(r.role == .coordinator && r.harnessID == "claude" && r.title == "Coordinator")
        #expect(r.accountID == nil && r.model == nil && r.effort == nil && r.initialPrompt == nil && !r.useWorktree)
    }

    @Test func gatewayForwardsItUnlessReadOnly() {
        #expect(AllowList.evaluate(.newSession(request), readOnly: false, deviceID: "me") == .forward)
        #expect(AllowList.evaluate(.newSession(request), readOnly: true, deviceID: "me") == .refuse("this device is read-only"))
    }
}
