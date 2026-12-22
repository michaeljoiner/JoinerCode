import Foundation
import JoinerProtocol

/// Background computer use: Mac apps driven through accessibility and events sent to the app's own process.
/// The owner's cursor and front app never change. The daemon answers these (JoinerAppDev `CUEngine`).
extension ToolCatalog {
    enum CUParams {
        static let app = str("app", "App name, bundle id or pid, as cu_apps lists it.", req: true)
        static let window = str("window", "Window id from cu_apps or part of its title. Default: the app's focused or main window.")
        static let ref = str("ref", "Element ref from cu_snapshot, such as a12. Preferred over coordinates.")
    }

    /// The app-only tool behind the Mac app's Stop Computer Use.
    public static let cuStopAllName = "cu_stop_all"

    static let computerUse: [ToolDefinition] = [
        makeTool("cu_apps", "List Mac apps", .computer,
             "Lists running Mac apps with bundle id, pid, windows (id, title, size) and whether you are approved for or already hold each one. Start here. Each app needs the owner's approval once per session; the first cu_ call on it asks them.",
             [], .readOnlyTool, timeout: 20),
        makeTool("cu_launch", "Start a Mac app", .computer,
             "Starts an app, or unhides a running one, without bringing it to the front, optionally opening a document. Asks the owner to approve the app first.",
             [str("app", "App name (TextEdit), bundle id (com.apple.TextEdit) or .app path.", req: true),
              str("document", "Absolute path of a file to open in it.")],
             .mutating, timeout: 150),
        makeTool("cu_snapshot", "App accessibility tree", .computer,
             "Returns the app's window as an accessibility tree: one line per element with a ref, role, label, value, state and frame (points from the window's top-left). Works while the app is in the background or behind other windows. Refs stay the same for an element across snapshots. Use refs with cu_click, cu_type and cu_scroll; this is faster and surer than screenshots.",
             [CUParams.app, CUParams.window, str("ref", "Only this element's subtree."),
              str("scope", "window (default), app (all windows) or menubar.", oneOf: ["window", "app", "menubar"]),
              int("maxLines", "Line cap, default 600.")],
             .readOnlyTool, timeout: 150),
        makeTool("cu_screenshot", "Window screenshot", .computer,
             "Captures one window of the app, even when it's behind other windows, as a JPEG at most 1280 px on the long side. cu_click x/y are pixels of the latest screenshot. Use it to check layout or when an element is missing from cu_snapshot. Needs Screen Recording (Screen & System Audio Recording) for JoinerCode Agents (joinerd).",
             [CUParams.app, CUParams.window], .readOnlyTool, timeout: 150),
        makeTool("cu_click", "Click", .computer,
             "Clicks an element in the background. With a ref it uses the element's accessibility action (press, show menu), which needs no pointer. With x/y it presses the element at that point when it has a press action, else sends the click to the app's process only. Reports what changed. Your clicks never move the owner's cursor.",
             [CUParams.app, CUParams.ref, num("x", "X in pixels of the latest cu_screenshot (or window points with space window)."),
              num("y", "Y, like x."), str("space", "image (default) or window.", oneOf: ["image", "window"]),
              str("button", "left (default) or right.", oneOf: ["left", "right"]), int("count", "1 (default), 2 or 3 for double or triple clicks."),
              CUParams.window,
              bool("foreground", "Last resort when a background click did nothing: brings the app forward for the click and puts everything back. Works only if the owner turned on the foreground fallback.")],
             .mutating, timeout: 150),
        makeTool("cu_type", "Type text", .computer,
             "Types into a field in the background: into the element with ref (focused within the app first), else the app's focused element. Inserts through accessibility when it can, else sends key events to the app only. replace clears the field first; submit presses Return after.",
             [CUParams.app, str("text", "Text to type.", req: true), CUParams.ref,
              bool("replace", "Replace the field's contents instead of inserting at the caret."), bool("submit", "Press Return (or confirm) after typing.")],
             .mutating, timeout: 150),
        makeTool("cu_key", "Press keys", .computer,
             "Sends a key or shortcut to the app only, such as return, escape, tab, down, cmd+a or shift+tab. With ref, focuses that element within the app first. For menu commands prefer cu_menu.",
             [CUParams.app, str("keys", "Key combination, such as cmd+shift+s or escape.", req: true), CUParams.ref,
              int("repeat", "Press it this many times, at most 50.")],
             .mutating, timeout: 150),
        makeTool("cu_scroll", "Scroll", .computer,
             "Scrolls a scroll area by pages in the background: the one holding ref, else at x/y of the latest screenshot, else the window's first scroll area.",
             [CUParams.app, str("direction", "up, down, left or right.", req: true, oneOf: ["up", "down", "left", "right"]),
              num("amount", "Pages, default 1."), CUParams.ref, num("x", "Screenshot pixel x."), num("y", "Screenshot pixel y.")],
             .mutating, timeout: 150),
        makeTool("cu_menu", "Choose a menu item", .computer,
             "Chooses an item from the app's menu bar by its path, such as [\"File\", \"New\"] or [\"Format\", \"Font\", \"Bold\"], without opening the menu on screen. Works for app commands (New, Open, Quit, Preferences); commands aimed at the front window or selection (Close, Select All, Bold) may not reach a background app, so use that window's controls by ref. An unknown name lists what that menu has.",
             [CUParams.app, strs("path", "Menu titles from the menu bar down.", req: true)],
             .mutating, timeout: 150),
        makeTool("cu_wait_for", "Wait for the app", .computer,
             "Waits until text appears (or disappears with gone) anywhere in the app's accessibility tree, or until ref goes away, without polling: it rechecks only when the app reports a change. Use it after an action that takes time.",
             [CUParams.app, str("text", "Text to wait for."), CUParams.ref, bool("gone", "Wait for the text or ref to go away instead."),
              num("timeout", "Seconds, default 10, max 60.")],
             .readOnlyTool, timeout: 150),
        makeTool("cu_release", "Release an app", .computer,
             "Hands an app back when you're done with it, so the owner's status card goes away and other agents can use it. Omit app to release all of yours. Your approval for the session stays.",
             [str("app", "App name, bundle id or pid. Omit for all.")], .idempotentMutating, timeout: 20),
    ]
}
