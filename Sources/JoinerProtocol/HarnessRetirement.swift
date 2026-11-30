import Foundation

/// Harnesses JoinerCode no longer offers, and the one that takes over their accounts, project
/// defaults and saved tabs. OpenCode 1.x gave way to OpenCode 2, which reads the same data folder
/// (`$XDG_DATA_HOME/opencode`) and imports the 1.x `auth.json` on first run, so the login carries over.
public enum HarnessRetirement {
    public static let replacements: [HarnessID: HarnessID] = ["opencode": "opencode2"]

    /// The harness to use for `id`: its replacement when it was retired, otherwise itself.
    public static func current(_ id: HarnessID) -> HarnessID { replacements[id] ?? id }

    /// The retired harness whose account folders `id` takes over, if any.
    public static func predecessor(of id: HarnessID) -> HarnessID? {
        replacements.first { $0.value == id }?.key
    }
}
