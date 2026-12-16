import SwiftUI
import JoinerProtocol

extension Attention {
    /// "Trust this folder?" from the daemon's Claude trust-prompt detection (Trust / Exit).
    var isTrustPrompt: Bool { kind == .permission && title.hasPrefix("Trust this folder") }

    /// A card with nothing to answer from here: no choices and no text field. The daemon raises one
    /// for a dialog it sees on the agent's screen but can't read.
    var isTerminalOnly: Bool { kind == .question && options.isEmpty && !acceptsText }
}
