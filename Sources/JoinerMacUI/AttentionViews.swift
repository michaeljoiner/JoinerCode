import SwiftUI
import JoinerProtocol

/// What the agent is asking, as one line of text.
@MainActor func attentionText(_ a: Attention, lowercase: Bool = false) -> Text {
    if a.isTrustPrompt { return Text(a.title).fontWeight(.semibold) }
    return switch a.kind {
    case .permission:
        Text("\(lowercase ? "wants to run" : "Wants to run") \(Text(a.title).font(JC.mono(JC.Size.bodySmall)).foregroundStyle(JC.amberCode))")
    case .question:
        Text("\(lowercase ? "asks:" : "Asks:") \(a.title)")
    default:
        Text(a.title)
    }
}

extension Attention {
    /// "Trust this folder?" from the daemon's Claude trust-prompt detection (Trust / Exit).
    var isTrustPrompt: Bool { kind == .permission && title.hasPrefix("Trust this folder") }

    /// A card with nothing to answer from here: no choices and no text field. The daemon raises one
    /// for a dialog it sees on the agent's screen but can't read.
    var isTerminalOnly: Bool { kind == .question && options.isEmpty && !acceptsText }
}
