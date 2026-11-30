import Testing
import Foundation
import CryptoKit
import JoinerProtocol
@testable import JoinerRemoteKit

@Suite struct KitTests {
    @Test func qrPayloadRoundTrips() throws {
        let p = PairingPayload(macName: "Mac mini", macPublicKey: Data(repeating: 7, count: 32), hosts: ["100.64.1.2", "mac.tail1.ts.net"],
                               port: 7651, secret: Data(repeating: 9, count: 32), expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
        let s = p.qrString
        #expect(s.hasPrefix("JCPAIR1:"))
        #expect(!s.contains("="))
        #expect(PairingPayload(qrString: s) == p)
        #expect(PairingPayload(qrString: "JCPAIR1:abc") == nil)
        #expect(PairingPayload(qrString: "https://example.com") == nil)
    }

    @Test func pairingCodeIsSixDigitsAndStable() {
        let h = Data(repeating: 3, count: 32)
        let c = PairingCode.code(handshakeHash: h)
        #expect(c.count == 6 && c.allSatisfy(\.isNumber))
        #expect(c == PairingCode.code(handshakeHash: h))
        #expect(c != PairingCode.code(handshakeHash: Data(repeating: 4, count: 32)))
    }

    @Test func pushSealOpenRoundTrip() throws {
        let key = Data((0..<32).map { UInt8($0) })
        let c = PushContent(title: "atlas needs you", body: "swift build", threadID: "proj", category: "ATTENTION_PERMISSION",
                            attentionID: "a1", attentionVersion: 2, sessionID: "s1", risk: .low,
                            options: [.init(id: "yes", label: "Yes")], acceptsText: false)
        let sealed = try RemotePush.seal(c, pushKey: key)
        #expect(RemotePush.open(["e": sealed], pushKey: key) == c)
        #expect(RemotePush.open(["e": sealed], pushKey: Data(repeating: 1, count: 32)) == nil)
        #expect(RemotePush.open([:], pushKey: key) == nil)
        #expect(!sealed.contains("swift build"))
    }

    @Test func framesRoundTrip() throws {
        let m = RemoteMessage.event(seq: 5, event: .attentionResolved(id: "a", by: .ios))
        guard case .message(.event(let seq, _)) = try RemoteFrame.decode(RemoteFrame.message(m).encode()) else { Issue.record("decode"); return }
        #expect(seq == 5)
        guard case .terminal(let sid, let bytes) = try RemoteFrame.decode(RemoteFrame.terminal(sessionID: "abc", bytes: Data([1, 2, 3])).encode()) else {
            Issue.record("decode"); return
        }
        #expect(sid == "abc" && bytes == Data([1, 2, 3]))
        #expect(throws: RemoteError.self) { _ = try RemoteFrame.decode(Data([0x09, 1])) }
    }
}
