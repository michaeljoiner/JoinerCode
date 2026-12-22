import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// Details shows an agent's whole last message, not the 280 characters the session carries.
struct InboxFullMessageTests {
    private func turn(_ id: String, _ kind: ReadableTurn.Kind, _ text: String) -> ReadableTurn {
        ReadableTurn(id: id, kind: kind, text: text)
    }

    @Test func findsTheMessageTheCardCut() {
        let full = "I've added this as task #10.\n\nColor theme is already chosen from a grid of swatches, and the Looks cards preview themselves."
        let clipped = String(full.prefix(60)) + "…"
        let turns = [turn("1", .agent, "Older reply"), turn("2", .agent, full), turn("3", .tool, "Bash")]
        #expect(AppModel.fullMessage(clipped: clipped, turns: turns) == full)
    }

    @Test func neverShowsAnotherMessage() {
        let turns = [turn("1", .agent, "Something else entirely, and long enough to be cut off somewhere.")]
        #expect(AppModel.fullMessage(clipped: "I've added this as task #10…", turns: turns) == nil)
        // Not cut: nothing to fetch.
        #expect(AppModel.fullMessage(clipped: "Short and whole", turns: turns) == nil)
    }
}
