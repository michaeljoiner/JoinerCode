import SwiftUI
import JoinerProtocol

/// The widgets use the app's palette and state words (`Shared/Palette.swift`).
typealias WT = JC

extension JC {
    static func color(_ state: SessionState, needs: Bool = false) -> Color {
        needs ? amber : state.color
    }
}
