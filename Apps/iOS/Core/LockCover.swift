import SwiftUI
import UIKit

/// The Face ID cover in its own window above the app's, so it also hides sheets and what the app
/// switcher captures. The root view shows and hides it; a hidden window takes no touches.
@MainActor
final class LockCover {
    static let shared = LockCover()

    private var window: UIWindow?

    func show(_ visible: Bool, model: AppModel) {
        guard visible else {
            window?.isHidden = true
            return
        }
        if window == nil {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            guard let scene = scenes.first(where: { $0.activationState != .unattached }) ?? scenes.first else { return }
            let window = UIWindow(windowScene: scene)
            window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
            let host = UIHostingController(rootView: AnyView(LockView().environment(model).preferredColorScheme(.dark)))
            host.view.backgroundColor = .clear
            window.rootViewController = host
            self.window = window
        }
        window?.isHidden = false
    }
}
