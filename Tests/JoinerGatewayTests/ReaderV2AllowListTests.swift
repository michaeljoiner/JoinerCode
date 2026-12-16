import Testing
import Foundation
import JoinerProtocol
@testable import JoinerGateway

@Suite struct ReaderV2AllowListTests {
    @Test func readerV2CommandsAreForwardedAndStateChangesRefuseReadOnlyPhones() {
        let sid = "s1"
        let changing: [Command] = [
            .interruptSession(id: sid), .messageWithMode(sessionID: sid, text: "x", mode: .queue),
            .editQueuedMessage(sessionID: sid, messageID: "m", text: nil), .handoffSession(id: sid, toChatMode: true),
            .restoreCheckpoint(sessionID: sid, refName: "r"),
        ]
        for c in changing {
            #expect(AllowList.evaluate(c, readOnly: false) == .forward)
            #expect(AllowList.evaluate(c, readOnly: true) == .refuse("this device is read-only"))
            #expect(!AllowList.isRead(c))
        }
        for c in [Command.listCheckpoints(sessionID: sid), .checkpointDiff(sessionID: sid, fromRef: "a", toRef: nil)] {
            #expect(AllowList.evaluate(c, readOnly: true) == .forward)
            #expect(AllowList.isRead(c))
        }
        let page = ReadableTurnsPage(available: true)
        #expect(!AllowList.hidden(.readerDelta(sessionID: sid, seq: 1, page: page)))
    }
}
