import SwiftUI
import JoinerProtocol

/// The widgets use the app's tokens (`Shared/Tokens.swift`) and state words (`Shared/Palette.swift`).
typealias WT = JC

extension JC {
    static func color(_ state: SessionState, needs: Bool = false) -> Color {
        needs ? QI.attention : state.color
    }
}
