import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

/// A message sent to a Claude chat session shows at once, before the CLI writes it to the transcript
/// (which for one sent mid-turn waits until the CLI takes it in).
struct OwnerEchoTests {
    @Test func anEchoShowsUntilTheTranscriptWritesTheMessage() {
        var steps = ReadableLiveSteps()
        steps.echo(ownerText: "check the iPad logs")
        let shown = steps.unwritten(known: { _ in false })
        #expect(shown.count == 1 && shown[0].kind == .owner && shown[0].streaming == true)
        // Another owner message doesn't clear it; the same one, written, does.
        steps.dropEchoes(writtenIn: [ReadableTurn(id: "u1", kind: .owner, text: "something else")])
        #expect(!steps.isEmpty)
        steps.dropEchoes(writtenIn: [ReadableTurn(id: "u2", kind: .owner, text: "check the iPad logs\n")])
        #expect(steps.isEmpty)
    }

    /// Every push hands the chat stream's blocks to `replaceStreaming`; the echo isn't one of them and
    /// must stay marked streaming, or a client keeps it for good below the replies.
    @Test func anEchoStaysStreamingThroughStreamUpdates() {
        var steps = ReadableLiveSteps()
        let t0 = Date()
        steps.echo(ownerText: "update me", now: t0)
        steps.replaceStreaming([], now: t0.addingTimeInterval(1))
        steps.replaceStreaming([], now: t0.addingTimeInterval(30))
        let shown = steps.unwritten(known: { _ in false }, now: t0.addingTimeInterval(30))
        #expect(shown.count == 1 && shown[0].streaming == true)
    }

    @Test func anEchoTheTranscriptNeverMatchesGoesSoonAfterTheTurnEnds() {
        var steps = ReadableLiveSteps()
        let t0 = Date()
        steps.echo(ownerText: "hello", now: t0)
        // Mid-turn it waits (the CLI takes the message in at its next step).
        #expect(steps.unwritten(known: { _ in false }, now: t0.addingTimeInterval(300)).count == 1)
        steps.finishEchoes(now: t0.addingTimeInterval(300))
        #expect(steps.unwritten(known: { _ in false }, now: t0.addingTimeInterval(320)).isEmpty)
    }
}

/// What the Coordinator reads when the user approves or dismisses one of its proposals.
struct ProposalResolvedDigestTests {
    @Test func theDigestSaysWhatTheUserDecided() {
        var c = DigestCoalescer()
        _ = c.add(DigestEvent(key: "proposal:1", title: "Start Replay test fixes", kind: .proposalResolved(approved: true, problems: [])))
        _ = c.add(DigestEvent(key: "proposal:2", title: "Start Audit", kind: .proposalResolved(approved: false, problems: [])))
        #expect(!c.hasActionable)
        let text = c.drain() ?? ""
        #expect(text.contains("approved your proposal \"Start Replay test fixes\" and it is done"))
        #expect(text.contains("dismissed your proposal \"Start Audit\""))
    }
}
