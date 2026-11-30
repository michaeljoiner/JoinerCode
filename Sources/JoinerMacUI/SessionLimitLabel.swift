import Foundation
import JoinerProtocol

extension Session {
    /// The state as rows show it, with the account's usage limit when one holds the agent:
    /// "Limit, resets 9:40 PM", "done · limit, resets 9:40 PM", "done · limit, retry 9:40 PM".
    /// A working agent got answers, so its row says working even while the hold is still lifting.
    var stateLabelWithLimit: String {
        if state == .rateLimited { return Self.limitText(usageLimit, capitalized: true) }
        guard let hold = usageLimit, state != .exited, state != .working, state != .starting else { return state.label }
        return "\(state.label) · " + Self.limitText(hold, capitalized: false)
    }

    /// "Limit, resets 9:40 PM" when the reset is known, "Limit, retry 9:40 PM" with only a next try,
    /// else "Limit".
    static func limitText(_ hold: UsageLimitHold?, capitalized: Bool) -> String {
        let word = capitalized ? "Limit" : "limit"
        let time = { (d: Date) in d.formatted(date: .omitted, time: .shortened) }
        if let r = hold?.resetsAt { return "\(word), resets \(time(r))" }
        if let t = hold?.retryAt { return "\(word), retry \(time(t))" }
        return word
    }
}
