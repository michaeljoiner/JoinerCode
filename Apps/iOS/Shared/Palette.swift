import SwiftUI
import JoinerProtocol

/// The app's original color names and the agent state table, shared by the app and the widget
/// extension so the two can't drift. Every color is an alias of a Quiet Inbox token (`Tokens.swift`),
/// except the Claude brand color. Fonts and app-only styles extend `JC` in `Core/Theme.swift`.
enum JC {
    static let bg = QI.bg
    static let accent = QI.accent
    static let onAccent = QI.onAccent
    static let amber = QI.attention
    /// Text on amber.
    static let amberInk = QI.onAttention
    static let orange = QI.attention
    static let purple = QI.coordinator
    static let green = QI.done
    static let red = QI.error
    static let text = QI.text
    static let text2 = QI.textMuted
    static let line = QI.separator
    static let surface = QI.control
    /// Behind code, commands and diffs: no outline, like the Mac.
    static let codeFill = QI.panel
    /// Brand color, used at glyph size.
    static let claude = Color(red: 0.851, green: 0.467, blue: 0.341)     // #D97757

    /// One size for the large symbol on empty, lock and pairing screens (light weight).
    static let heroIcon: CGFloat = 40
}

extension SessionState {
    /// The Mac's words in sentence case, for the app, the widgets and the Live Activity.
    var label: String {
        switch self {
        case .starting: "Starting"
        case .ready: "Ready"
        case .working: "Working"
        case .needsInput: "Needs you"
        case .waitingForResources: "Waiting"
        case .done: "Done"
        case .error: "Error"
        case .rateLimited: "Limit reached"
        case .parked: "Parked"
        case .exited: "Exited"
        }
    }

    /// Color for the state's mark, matching the Mac. Color means "needs you" or "failed"; working and
    /// starting carry the accent (the spinner). Everything else is quiet.
    var color: Color {
        switch self {
        case .needsInput: QI.attention
        case .error: QI.error
        case .working, .starting: QI.accent
        case .done, .ready, .rateLimited, .waitingForResources, .parked, .exited: QI.textMuted
        }
    }

    /// Color for the state's word: only "needs you" and an error stand out, in the text variants of
    /// their colors. Everything else is quiet.
    var labelColor: Color {
        switch self {
        case .needsInput: QI.attentionText
        case .error: QI.errorText
        default: QI.textMuted
        }
    }
}
