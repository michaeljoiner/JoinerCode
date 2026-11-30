import Foundation

/// Decides which writes to a message field still count. Dictation results and the field's own
/// autocorrect can land after a send; without this the sent text reappears in the field.
struct ComposerDraft: Equatable {
    /// Bumped by every send and every new dictation session. A dictation callback carries the value
    /// it started with and is dropped when that is no longer current.
    private(set) var epoch = 0
    /// Changes on every send. Used as the text field's identity so UIKit drops any marked text,
    /// inline prediction or autocorrect candidate it still holds for the old message.
    private(set) var fieldID = 0

    /// Starts a dictation session and returns the token its callbacks must present.
    mutating func beginDictation() -> Int {
        epoch &+= 1
        return epoch
    }

    func accepts(_ session: Int) -> Bool { session == epoch }

    /// The trimmed message to send, or nil when there is nothing to send. Invalidates every
    /// dictation session and renews the field identity, so the caller can clear the text at once.
    mutating func commitSend(of text: String, allowEmpty: Bool = false) -> String? {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty || allowEmpty else { return nil }
        epoch &+= 1
        fieldID &+= 1
        return message
    }

    /// True when the field holds the message that was just sent, meaning it came back after the clear.
    static func resurfaced(current: String, sent: String) -> Bool {
        current.trimmingCharacters(in: .whitespacesAndNewlines) == sent
    }
}
