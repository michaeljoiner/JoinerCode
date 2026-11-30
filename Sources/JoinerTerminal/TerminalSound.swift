import AppKit

/// The app's beeps, behind JoinerCode's mute switch (`SoundMute` in the Mac app sets `muted`).
public enum TerminalSound {
    @MainActor public static var muted = false

    /// `TerminalSound.beep()`, unless JoinerCode is muted.
    @MainActor public static func beep() {
        if !muted { TerminalSound.beep() }
    }
}
