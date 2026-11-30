import Foundation
import GhosttyTerminal

/// Owns the single shared Ghostty app/config. Created lazily on first use.
///
/// What every surface gets, in order (later lines win): the user's own Ghostty config, the fixed
/// `overrides`, then the active `TerminalStyle` (font, spacing, cursor, opacity) with its palette
/// for the current light or dark appearance.
@MainActor
enum TerminalEngine {
    /// The app's knobs: the glass slider's opacity and the zoomed font size.
    private(set) static var theme = TerminalTheme.default
    /// The look, from `TerminalStyleStore`.
    private(set) static var style = TerminalStyleStore.shared.style
    /// The app's zoom as a ratio of the style's size, so a new style keeps the zoom.
    private static var zoom: Float = 1

    /// Built on first use (the first surface): a style or theme applied before then is only stored.
    static var controller: TerminalController {
        if let made { return made }
        let c = makeController()
        made = c
        return c
    }
    private static var made: TerminalController?

    /// Lines appended after the user's own config, so they win. The style's lines come after these.
    static let overrides = """
    window-decoration = none
    confirm-close-surface = false
    scrollback-limit = 8000000
    resize-overlay = never
    macos-titlebar-style = hidden
    """

    /// The font size every surface shows: the style's, times the app's zoom.
    static var fontSize: Float {
        theme.fontSize ?? style.fontSize
    }

    static func userConfigText() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.config/ghostty/config",
            "\(home)/.config/ghostty/config.ghostty",
            "\(home)/Library/Application Support/com.mitchellh.ghostty/config",
            "\(home)/Library/Application Support/com.mitchellh.ghostty/config.ghostty",
        ]
        return candidates
            .compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            .joined(separator: "\n")
    }

    private static func makeController() -> TerminalController {
        let user = userConfigText()
        let base = user.isEmpty ? overrides : user + "\n" + overrides
        let controller = TerminalController(
            configSource: .generated(base),
            theme: style.theme,
            terminalConfiguration: configuration()
        )
        if controller.lastConfigurationIssue != nil, !user.isEmpty {
            // The user's file has errors; fall back to our defaults rather than theirs.
            return TerminalController(
                configSource: .generated(overrides),
                theme: style.theme,
                terminalConfiguration: configuration()
            )
        }
        return controller
    }

    /// The style's config at the current size and glass opacity.
    static func configuration() -> TerminalConfiguration {
        style.configuration(fontSize: fontSize, glassOpacity: theme.backgroundAlpha, defaultFamily: TerminalFonts.defaultFamily)
    }

    /// New glass opacity or zoom from the app.
    static func apply(_ newTheme: TerminalTheme) {
        guard newTheme != theme else { return }
        theme = newTheme
        zoom = newTheme.fontSize.map { $0 / style.fontSize } ?? 1
        push()
    }

    /// A new look from `TerminalStyleStore`. Keeps the app's zoom.
    static func apply(style newStyle: TerminalStyle) {
        guard newStyle != style else { return }
        style = newStyle
        theme.fontSize = zoom == 1 ? nil : (newStyle.fontSize * zoom).rounded()
        push()
    }

    private static var lastFontSize: Float?

    private static func push() {
        guard let controller = made else { return }
        controller.setTheme(style.theme)
        controller.setTerminalConfiguration(configuration())
        // Each surface also gets the size as a binding action: Ghostty leaves a surface whose size
        // was ever set on its own alone on a config change, and this keeps every one in step.
        let size = fontSize
        guard size != lastFontSize else { return }
        lastFontSize = size
        LiveSurfaces.forEach { $0.performBindingAction("set_font_size:\(size)") }
    }

    /// Title the wrapper emits when the command ends; never forwarded to `onTitleChange`.
    static let exitSentinel = "__joinercode_exit__"

    /// libghostty never reports a command surface's exit to the embedder: upstream's embedded
    /// runtime (`src/apprt/embedded.zig`, unchanged in 1.4.0) forces `wait-after-command = true`
    /// whenever a surface has a `command`, and `wait_after_command: false` can't turn it back off.
    /// So the exit only prints "Process exited" and sends `show_child_exited`, which the wrapper
    /// doesn't forward, and `close_surface_cb` waits for a keypress. Hence the tiny `sh` wrapper that
    /// emits an OSC title sentinel when the command ends. `trap : INT QUIT` keeps the wrapper alive
    /// on Ctrl-C while the child (handlers reset on exec) still dies normally. The live test
    /// `nativeCloseStillMissing` tells us when this can go.
    static func commandString(_ argv: [String]) -> String? {
        guard !argv.isEmpty else { return nil }
        func sq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = "trap : INT QUIT; \"$@\"; printf '\\033]2;\(exitSentinel)\\007'"
        return (["/bin/sh", "-c", script, "jc"] + argv).map(sq).joined(separator: " ")
    }
}

/// Every surface that exists right now, held weakly, so a style or zoom change reaches each one.
@MainActor
enum LiveSurfaces {
    private final class Box { weak var surface: TerminalSurface?; init(_ s: TerminalSurface) { surface = s } }
    private static var boxes: [ObjectIdentifier: Box] = [:]

    static func add(_ s: TerminalSurface) {
        boxes = boxes.filter { $0.value.surface != nil }
        boxes[ObjectIdentifier(s)] = Box(s)
    }

    static func remove(_ s: TerminalSurface) { boxes[ObjectIdentifier(s)] = nil }

    static var count: Int { boxes.values.count(where: { $0.surface != nil }) }

    static func forEach(_ body: (TerminalSurface) -> Void) {
        for box in boxes.values { if let s = box.surface { body(s) } }
    }
}
