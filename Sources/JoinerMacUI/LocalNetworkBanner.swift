import Foundation

enum LocalNetworkBanner {
    /// Off the main thread: launchctl waits for the old daemon to stop.
    static func restartService() {
        Task.detached(priority: .userInitiated) { LoginItems.restartDaemon() }
    }
}
