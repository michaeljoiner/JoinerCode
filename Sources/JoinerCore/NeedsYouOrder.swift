import Foundation
import JoinerProtocol

/// The one order for Needs you on every client (Mac, iPhone, Android, Windows): questions and permission
/// requests, then proposals, then failures and other trouble (errors, limits, resources), then idle
/// prompts. Oldest first inside a group, then by id so equal times keep a fixed order. Kotlin
/// (`store/NeedsYouOrder.kt`) and Rust (`jc-protocol/src/needs_you_order.rs`) mirror this with the same
/// test cases.
public enum NeedsYouOrder {
    /// Group of a card by its kind. Lower comes first.
    public static func group(_ kind: AttentionKind) -> Int {
        switch kind {
        case .permission, .question: 0
        case .error, .limit, .resources: 2
        case .idle: 3
        }
    }

    /// Group of an open proposal: after the questions, before the failures.
    public static let proposalGroup = 1

    /// One entry in Needs you.
    public enum Item: Sendable, Hashable, Identifiable {
        case attention(Attention)
        case proposal(Proposal)

        public var id: String {
            switch self {
            case .attention(let a): "attention:" + a.id
            case .proposal(let p): "proposal:" + p.id
            }
        }

        public var group: Int {
            switch self {
            case .attention(let a): NeedsYouOrder.group(a.kind)
            case .proposal: NeedsYouOrder.proposalGroup
            }
        }

        public var createdAt: Date {
            switch self {
            case .attention(let a): a.createdAt
            case .proposal(let p): p.createdAt
            }
        }
    }

    /// Whether `a` comes before `b`: by group, then oldest first, then by id.
    public static func precedes(group ga: Int, createdAt ca: Date, id ia: String,
                                group gb: Int, createdAt cb: Date, id ib: String) -> Bool {
        if ga != gb { return ga < gb }
        if ca != cb { return ca < cb }
        return ia < ib
    }

    /// Cards in Needs you order.
    public static func sorted(_ attentions: [Attention]) -> [Attention] {
        attentions.sorted {
            precedes(group: group($0.kind), createdAt: $0.createdAt, id: $0.id,
                     group: group($1.kind), createdAt: $1.createdAt, id: $1.id)
        }
    }

    /// Cards and proposals together, in Needs you order.
    public static func sorted(_ items: [Item]) -> [Item] {
        items.sorted {
            precedes(group: $0.group, createdAt: $0.createdAt, id: $0.id, group: $1.group, createdAt: $1.createdAt, id: $1.id)
        }
    }

    /// Cards and open proposals merged into one list, in Needs you order.
    public static func merged(attention: [Attention], proposals: [Proposal]) -> [Item] {
        sorted(attention.map(Item.attention) + proposals.map(Item.proposal))
    }
}
