import Foundation

/// Child processes for everything that shells out (git, gh, xcodebuild, simctl, adb, harness updaters).
/// One implementation so every caller gets the same guarantees: its own process group, a timeout that
/// kills the whole group, output caps, and a return even when a grandchild keeps the pipes open.
/// macOS only. See `ChildProcess`.
public enum JoinerProcess {
    public static let defaultOutputLimit = 4 * 1024 * 1024
}
