import Foundation
import JoinerBrowser

/// Things joinerd must stop before it exits: dev servers it started and the headless Chrome.
public enum DaemonShutdown {
    public static func stopHelpers() async {
        await DevServerManager.shared.stopAll()
        await BrowserEngine.shared.shutdown()
    }
}
