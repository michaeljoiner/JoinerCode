import Foundation
import CryptoKit
import JoinerProtocol

/// What a push carries once opened. The payload on the wire has a generic alert and an "e" field with
/// this JSON in an AES-GCM sealed box.
public struct PushContent: Codable, Sendable, Hashable {
    public var title: String
    public var body: String
    public var threadID: String?
    public var category: String
    public var attentionID: String?
    public var attentionVersion: Int?
    public var sessionID: String?
    public var risk: AttentionRisk?
    public var options: [Option]
    public var acceptsText: Bool
    /// The option an Allow button answers with, from `Attention.allowOption`. Nil: offer no Allow
    /// button (open the app instead). Nil in pushes from older Macs too.
    public var allowOptionID: String?
    /// The option a Deny button answers with, from `Attention.denyOption`. Nil: offer no Deny button.
    public var denyOptionID: String?
    /// Set on an approval push for a proposal (`PushContent.proposalCategory` or
    /// `proposalOpenCategory`): Approve and Dismiss answer it with `.resolveProposal`. Nil in
    /// attention pushes and in pushes from older Macs.
    public var proposalID: String?

    /// A proposal the owner may approve with one tap from the notification (starting agents, tasks).
    public static let proposalCategory = "PROPOSAL"
    /// A proposal that opens the app to be read first (a PR to ship, an instruction file edit).
    public static let proposalOpenCategory = "PROPOSAL_OPEN"

    public struct Option: Codable, Sendable, Hashable {
        public var id: String
        public var label: String
        public init(id: String, label: String) { self.id = id; self.label = label }
    }

    public init(title: String, body: String, threadID: String? = nil, category: String, attentionID: String? = nil,
                attentionVersion: Int? = nil, sessionID: String? = nil, risk: AttentionRisk? = nil,
                options: [Option] = [], acceptsText: Bool = false, allowOptionID: String? = nil, denyOptionID: String? = nil,
                proposalID: String? = nil) {
        self.title = title; self.body = body; self.threadID = threadID; self.category = category
        self.attentionID = attentionID; self.attentionVersion = attentionVersion; self.sessionID = sessionID
        self.risk = risk; self.options = options; self.acceptsText = acceptsText
        self.allowOptionID = allowOptionID; self.denyOptionID = denyOptionID
        self.proposalID = proposalID
    }
}

public enum RemotePush {
    /// Decrypts the "e" field of a push. Nil when it is missing or does not open with this key.
    public static func open(_ userInfo: [AnyHashable: Any], pushKey: Data) -> PushContent? {
        guard let b64 = userInfo["e"] as? String, let combined = Data(base64Encoded: b64),
              pushKey.count == 32,
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: pushKey)) else { return nil }
        return try? JSONDecoder().decode(PushContent.self, from: plain)
    }

    /// Encrypts content for the "e" field (Mac side): base64 of the 12-byte nonce, the ciphertext and the
    /// 16-byte tag. A fresh random nonce each time.
    public static func seal(_ content: PushContent, pushKey: Data) throws -> String {
        try seal(content, pushKey: pushKey, nonce: AES.GCM.Nonce())
    }

    /// `seal` with a chosen nonce, for fixed test vectors. Never reuse a nonce with a real key.
    static func seal(_ content: PushContent, pushKey: Data, nonce: AES.GCM.Nonce) throws -> String {
        // Sorted keys so a fixed nonce gives fixed bytes (a plain encoder's key order changes per run).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plain = try encoder.encode(content)
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: pushKey), nonce: nonce)
        guard let combined = box.combined else { throw RemoteError.badFrame }
        return combined.base64EncodedString()
    }

    /// Top-level key of the sealed body.
    public static let sealedKey = "e"
    /// Top-level key of the computer id, in the clear, so a phone paired with several computers knows
    /// which push key opens "e" (`PairingCode.computerID`, the phone's `PairedMac.id`).
    public static let computerIDKey = "c"

    /// The APNs body of an alert push: a generic alert the phone's notification extension replaces,
    /// the sealed content under "e", and the computer id under "c" (left out when nil).
    public static func alertPayload(sealed: String, computerID: String?, category: String, level: String) -> [String: Any] {
        let aps: [String: Any] = [
            "alert": ["title": "JoinerCode", "body": "An agent needs you"],
            "mutable-content": 1,
            // The phone's notification extension swaps in the sound picked in its Settings.
            "sound": "default",
            "interruption-level": level,
            "category": category,
        ]
        var body: [String: Any] = ["aps": aps, sealedKey: sealed]
        if let computerID { body[computerIDKey] = computerID }
        return body
    }

    /// The computer id a push carries in the clear. Nil in pushes from older Macs: try every key then.
    public static func computerID(_ userInfo: [AnyHashable: Any]) -> String? {
        guard let c = userInfo[computerIDKey] as? String, !c.isEmpty else { return nil }
        return c
    }

    /// Set on the silent push that removes a stale notification: the attention that was resolved.
    public static func resolvedAttentionID(_ userInfo: [AnyHashable: Any]) -> String? {
        userInfo["r"] as? String
    }
}
