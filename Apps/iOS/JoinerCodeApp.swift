import SwiftUI

@main
struct JoinerCodeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .animation(.snappy, value: model.banner)
        }
    }
}

#Preview("Agents (demo)") {
    RootView().environment(AppModel(demo: true))
}
