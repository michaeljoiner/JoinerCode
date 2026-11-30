import SwiftUI
import JoinerProtocol

/// The palette and the agent state table, shared by the app and the widget extension so the two can't
/// drift. Values follow the Mac app (`Sources/JoinerMacUI/Theme.swift`). Fonts and app-only styles
/// extend `JC` in `Core/Theme.swift`.
enum JC {
    static let bg = Color(red: 0.043, green: 0.043, blue: 0.047)
    static let accent = Color(red: 0.392, green: 0.824, blue: 1.0)       // #64D2FF
    static let onAccent = Color(red: 0.016, green: 0.125, blue: 0.169)   // #04202B
    static let amber = Color(red: 1.0, green: 0.702, blue: 0.251)        // #FFB340
    static let amberInk = Color(red: 0.141, green: 0.082, blue: 0.0)    // #241500, text on amber
    static let orange = Color(red: 1.0, green: 0.624, blue: 0.039)       // #FF9F0A, rate limited
    static let purple = Color(red: 0.749, green: 0.353, blue: 0.949)     // #BF5AF2, waiting for room
    static let green = Color(red: 0.188, green: 0.820, blue: 0.345)      // #30D158
    static let red = Color(red: 1.0, green: 0.271, blue: 0.227)          // #FF453A
    static let text = Color(red: 0.961, green: 0.961, blue: 0.969)       // #F5F5F7
    /// Same as the Mac and close to the system's secondary label.
    static let text2 = Color(red: 0.922, green: 0.922, blue: 0.961).opacity(0.62)
    static let line = Color.white.opacity(0.12)
    static let surface = Color.white.opacity(0.07)
    /// Behind code, commands and diffs: no outline, like the Mac.
    static let codeFill = Color.black.opacity(0.35)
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

    /// Accent colour for the state, matching the Mac. Working and idle states read as quiet text in
    /// labels; see `labelColor`.
    var color: Color {
        switch self {
        case .needsInput: JC.amber
        case .working: JC.accent
        case .done: JC.green
        case .error: JC.red
        case .rateLimited: JC.orange
        case .waitingForResources: JC.purple
        case .starting: JC.accent.opacity(0.6)
        case .ready: JC.green.opacity(0.8)
        case .parked, .exited: JC.text2
        }
    }

    /// Colour for the state's word: only the states that ask for something are coloured.
    var labelColor: Color {
        switch self {
        // A usage limit is quiet, as on the Mac: it waits on the clock, not on the person.
        case .needsInput, .error, .done: color
        default: JC.text2
        }
    }
}
