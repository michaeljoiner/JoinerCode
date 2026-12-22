import Foundation
import JoinerProtocol

// App development tools added in v2: UI tree, flows, logs, perf, screenshot studio.
extension ToolCatalog {
    private static let platform = str("platform", "ios or android. Omit to infer it from device or from the booted devices.", oneOf: ["ios", "android"])
    private static let device = str("device", "Simulator udid or emulator serial; it also sets the platform. Omit to use the device you booted, else the only booted one no other agent holds.")
    private static let target = str("bundle_or_package", "iOS bundle id or Android package name of the app.", req: true)
    private static let project = str("project", "Project root folder. Omit to use the session's project.")
    private static let detail = str("detail", "concise (default) or full: more lines, every element or frame.", oneOf: ["concise", "full"])

    static let settle = bool("settle", "Default true: wait for the screen to settle (at most about 3 s) and return only what changed. false returns at once.")

    static let appDevExtra: [ToolDefinition] = [
        // MARK: UI driving
        makeTool("ui_tree", "UI tree", .mobile,
             "Reads the running app's accessibility tree as compact lines: - role \"label\" [id=...] [ref=eN] (x,y,w,h). Refs are for ui_tap and ui_type. Much cheaper than a screenshot for finding targets and reading text. iOS via AXe, Android via uiautomator.",
             [platform, device, bool("interactive_only", "Only buttons, fields, switches and other controls. Default true (full: false)."),
              int("max_nodes", "Cap on lines returned. Default 150 (full: 400)."), detail], .readOnlyTool, timeout: 60),
        makeTool("ui_tap", "Tap", .mobile,
             "Taps an element by ref (from the latest ui_tree), accessibility id or visible label (exact, then case-insensitive, then contains), or a point with x and y (points on iOS, pixels on Android). duration_s makes it a long press. Returns what changed on screen, with refs, so no ui_tree is needed before or after.",
             [platform, device, str("ref", "Ref such as e3 from the latest ui_tree."), str("id", "Accessibility identifier (iOS) or resource id (Android)."),
              str("label", "Visible text or accessibility label."), num("x", "X of a point to tap, for spots with no element."),
              num("y", "Y of the point."), num("duration_s", "Hold for this many seconds (long press)."), settle], .mutating, timeout: 60),
        makeTool("ui_type", "Type text", .mobile,
             "Types text into the focused field; with ref, taps that element first. Returns what changed on screen. On Android, spaces are sent as %s and some symbols may not type; keep text simple.",
             [platform, device, str("text", "Text to type.", req: true), str("ref", "Ref of the field to focus first, from the latest ui_tree."), settle], .mutating, timeout: 60),
        makeTool("ui_wait_for", "Wait for element", .mobile,
             "Waits server-side until an element with this label or id is visible (or gone, with gone true), checking the tree with backoff. Use after taps, launches and navigation instead of sleeping or screenshot loops. Fails at timeout_s (default 10, max 120) listing the labels on screen.",
             [platform, device, str("label", "Visible text or accessibility label."), str("id", "Accessibility id or resource id."),
              num("timeout_s", "Seconds to wait. Default 10."), bool("gone", "Wait for the element to disappear instead.")], .readOnlyTool, timeout: 150),
        makeTool("ui_assert", "Assert element", .mobile,
             "Checks once whether an element with this label or id is visible (visible true, default) or not visible. Returns PASS, or FAIL with the labels on screen. Does not wait; use ui_wait_for when the screen may still be changing.",
             [platform, device, str("label", "Visible text or accessibility label."), str("id", "Accessibility id or resource id."),
              bool("visible", "Expected visibility. Default true.")], .readOnlyTool, timeout: 60),

        // MARK: Android emulator
        makeTool("emu_snapshot", "Emulator snapshot", .android,
             "Saves, loads, lists or deletes a named emulator snapshot. Save after reaching a hard state (signed in, onboarding done) and load to return in about a second instead of replaying steps. Names: letters, digits, dot, dash, underscore.",
             [str("serial", "Emulator serial. Omit to use the only running emulator."),
              str("action", "save, load, list or delete.", req: true, oneOf: ["save", "load", "list", "delete"]), str("name", "Snapshot name (not needed for list).")],
             .mutating, timeout: 150),
        makeTool("emu_animations", "Emulator animations", .android,
             "Turns the three global animation scales (window, transition, animator) off or on. Turn them off before UI flows and screenshots for steadier timing; on restores the defaults.",
             [str("serial", "Emulator serial. Omit to use the only running emulator."), str("mode", "off or on.", req: true, oneOf: ["off", "on"])],
             .idempotentMutating, timeout: 45),

        makeTool("emu_rotate", "Rotate emulator", .android,
             "Turns the emulator to an orientation, or a quarter turn left or right, with auto-rotate off so it stays put. Apps locked to portrait stay as they are. Take a fresh ui_tree afterwards: coordinates change.",
             [str("serial", "Emulator serial. Omit to use the only running emulator."),
              str("orientation", "Orientation to set.", oneOf: DeviceOrientation.allCases.map(\.rawValue)),
              str("direction", "Quarter turn from the current orientation.", oneOf: ["left", "right"])], .idempotentMutating, timeout: 45),
        makeTool("emu_record", "Record emulator screen", .android,
             "Records the emulator screen to an mp4 with screenrecord. start begins a recording that stops by itself after time_limit_s (default and max 180); stop ends it early, copies the file to the Mac and returns its path. One recording per emulator. Feed the file to app_preview_make for App Store previews.",
             [str("serial", "Emulator serial. Omit to use the only running emulator."),
              str("action", "start or stop.", req: true, oneOf: ["start", "stop"]),
              int("time_limit_s", "start: stop by itself after this many seconds, 1 to 180. Default 180."),
              str("path", "start: output .mp4 path on the Mac. Default is a temp file.")], .mutating, timeout: 240),

        // MARK: Simulator
        makeTool("sim_home", "Home button", .iosSimulator,
             "Presses a hardware control on the simulator: home (default) goes to the home screen, lock locks or wakes the screen, shake sends a shake gesture to the app in front, siri opens Siri. Needs AXe for home, lock and siri.",
             [str("udid", "Simulator udid. Omit to use the only booted simulator."),
              str("button", "home, lock, shake or siri. Default home.", oneOf: ["home", "lock", "shake", "siri"])], .mutating, timeout: 30),
        makeTool("sim_clone", "Clone simulator", .iosSimulator,
             "Clones a simulator (apps, data, settings) into a new one with the given name and returns its udid. The source must be shut down; the error says so if it is not. Use it to branch from a prepared state. For repeated runs see sim_golden.",
             [str("source_udid", "Udid of the simulator to copy, from sim_list.", req: true), str("name", "Name for the clone.", req: true)], .mutating, timeout: 330),
        makeTool("sim_erase", "Erase simulator", .iosSimulator,
             "Erases a simulator back to factory state (removes apps, data, settings). The simulator must be shut down. Destructive for that device only.",
             [str("udid", "Simulator udid.", req: true)], .destructiveTool, timeout: 120),
        makeTool("sim_golden", "Golden simulator", .iosSimulator,
             "Reusable starting states. save: store a prepared, shut-down simulator (app installed, signed in) as golden <name>. boot: boot a fresh clone of it and return the udid (takes a device lease; the clone shuts down when your session ends). list: goldens and clones. cleanup: delete shut-down clones. Goldens are never booted directly.",
             [str("action", "save, boot, list or cleanup.", req: true, oneOf: ["save", "boot", "list", "cleanup"]),
              str("name", "Golden name. Default \"default\"."), str("udid", "For save: the shut-down simulator to save."),
              bool("replace", "For save: overwrite an existing golden with this name.")], .mutating, timeout: 600),

        // MARK: Maestro
        makeTool("flow_list", "List Maestro flows", .mobile,
             "Lists Maestro flow files (.yaml) in the project's .maestro folder with their appId and command count. Also tells you if maestro is not installed. Cheap.",
             [project, str("dir", "Folder to scan, relative to the project. Default .maestro.")], .readOnlyTool, timeout: 45),
        makeTool("flow_run", "Run Maestro flow", .mobile,
             "Runs one Maestro flow on the booted simulator or emulator as a heavy job (waits for the lock; can take minutes). Returns pass or fail, per-step results, the failing step and a failure screenshot path. If maestro is not installed, nothing runs and the result says how to install it. If the heavy-job lock is busy it returns queued with a waitId and keeps your place; you will get a message when the slot is yours, then call again with the same arguments and that waitId. Do not call again or check system_status before that message.",
             [platform, device, str("file", "Flow file, absolute or relative to the project.", req: true), project,
              strs("env", "NAME=value entries for ${NAME} in the flow, such as a test password."), ToolCatalog.waitId], .mutating, timeout: 1000),
        makeTool("flow_write", "Write Maestro flow", .mobile,
             "Saves a Maestro flow to <project>/.maestro/<name>.yaml after a sanity check (appId header, --- separator, at least one command, no tabs, balanced quotes). Fails with the problems if the check does not pass, and will not overwrite unless overwrite is true.",
             [str("name", "File name without path, such as login-flow.", req: true), str("yaml", "Full flow YAML.", req: true),
              project, bool("overwrite", "Replace an existing flow.")], .mutating, timeout: 30),

        makeTool("flow_record", "Record Maestro flow", .mobile,
             "Records your own taps, typing, swipes, launches, waits and asserts on a device as a Maestro flow, so later checks replay without you. start, do the steps, then stop with a name to save .maestro/<name>.yaml. Elements are saved by id or label. Text for password fields is never saved; it becomes a variable for flow_run's env.",
             [str("action", "start, stop (save) or cancel.", req: true, oneOf: ["start", "stop", "cancel"]), platform, device,
              str("name", "For stop: file name without path."), str("bundle_or_package", "For stop: the app, if you didn't launch it while recording."),
              project, bool("overwrite", "Replace an existing flow.")], .mutating, timeout: 60),
        makeTool("proof_sheet", "Proof sheet", .mobile,
             "Captures the app's screens on iOS and Android devices into one labelled picture, saves it with the full shots to the owner's Showcase, and lists failures. Use it before saying UI work is done. Install the app first. Boots a missing device only when one is free, then shuts it down. If the lock is busy it returns queued with a waitId; call again with it when you get the slot message.",
             [str("ios_app", "iOS bundle id."), str("android_app", "Android package name."),
              strs("devices", "Simulator names or udids, AVD names or serials, or golden:<name> for a fresh clone of a sim_golden. Omit to use the booted ones you may use."),
              str("screens_json", "JSON array of {\"name\",\"flow\" or \"deepLink\",\"launchArguments\",\"settle\"}. Omit to use the store capture plan's screens, else the .maestro flows, else the launch screen."),
              strs("appearances", "light, dark or both. Omit to leave as it is."), strs("text_sizes", "default, large, largest. Omit to leave as it is."),
              str("title", "Page title. Default Proof sheet; the same title again makes a new version."), project, ToolCatalog.waitId], .mutating, timeout: 3000),

        // MARK: Logs, crashes, perf
        makeTool("app_logs", "App logs", .mobile,
             "Recent log lines for one app: filtered to its process and level, repeats collapsed, about 120 lines, newest last. level error (default), warning, info or debug; grep narrows further. raw true returns the device log itself (simulator log or logcat), narrowed to the app's process when bundle_or_package is given.",
             [platform, device, str("bundle_or_package", "iOS bundle id or Android package name of the app. Required unless raw is true."),
              str("level", "error, warning, info or debug. Default error (raw: everything).", oneOf: ["error", "warning", "info", "debug"]),
              int("since_s", "iOS: look back this many seconds. Default 120."), str("grep", "Only lines containing this text (case-insensitive)."),
              bool("raw", "Unfiltered device log lines instead of the app's collapsed errors."), int("max_lines", "Cap on lines. Default 120, raw 200 (full: 400, raw 1000)."), detail],
             .readOnlyTool, timeout: 90),
        makeTool("device_appearance", "Light or dark appearance", .mobile,
             "Switches the simulator or emulator between light and dark appearance (system dark mode).",
             [platform, device, str("appearance", "light or dark.", req: true, oneOf: ["light", "dark"])], .idempotentMutating, timeout: 30),
        makeTool("crash_list", "List crashes", .mobile,
             "Lists crash reports for an app, newest first. iOS: .ips files in ~/Library/Logs/DiagnosticReports and the simulator's CrashReporter folder. Android: the logcat crash buffer. Returns ids for crash_read. Cheap.",
             [platform, device, target], .readOnlyTool, timeout: 60),
        makeTool("crash_read", "Read crash", .mobile,
             "Reads one crash from crash_list: exception type, signal, termination reason, app version and the crashed thread's top frames (iOS also the last exception backtrace). Short; raw reports are never returned. Android: pass the same bundle_or_package as crash_list.",
             [platform, device, str("id", "Id from crash_list.", req: true), str("bundle_or_package", "Android: same package given to crash_list."),
              int("max_frames", "Frames to show. Default 12 (full: 40)."), detail], .readOnlyTool, timeout: 60),
        makeTool("perf_trace", "Performance trace", .mobile,
             "Records a performance trace as a heavy job and returns a short summary, never the raw trace. template time (CPU hot spots), alloc (memory) or launch (startup time). The app must be installed, and running for time and alloc. Takes the recording length plus about 30 s. iOS uses xctrace; Android uses perfetto, gfxinfo and meminfo. If the heavy-job lock is busy it returns queued with a waitId and keeps your place; you will get a message when the slot is yours, then call again with the same arguments and that waitId. Do not call again or check system_status before that message.",
             [platform, device, target, str("template", "time (default), alloc or launch.", oneOf: ["time", "alloc", "launch"]),
              int("seconds", "Recording length, 3 to 60. Default 10."), ToolCatalog.waitId], .mutating, timeout: 600),

        // MARK: Screenshot studio
        makeTool("store_capture", "Capture store screenshots", .mobile,
             "Captures App Store screenshots for every device x locale x appearance x screen in a plan, with a clean 9:41 status bar. Simulators boot stock, one at a time, under the device lease. Locales go in as launch arguments, so the app must honor them. Writes <project>/.joiner/store/<locale>/<device>/NN.png, 10 to 20 s per shot. A simulator another agent holds is skipped unless force is true. If the lock is busy it returns queued with a waitId and keeps your place; when you get the slot message, call again with the same arguments and that waitId. Don't call again or check system_status before then.",
             [str("plan_json", "Plan JSON string: {\"bundleId\":\"com.x\",\"devices\":[\"iPhone 17 Pro\"],\"locales\":[\"en-US\"],\"appearances\":[\"light\",\"dark\"],\"screens\":[{\"name\":\"home\",\"deepLink\":\"app://home\",\"flow\":\".maestro/home.yaml\",\"launchArguments\":[],\"settle\":1.5}]}. A screen uses a Maestro flow (heavy job) or a deep link. The second appearance writes NN-dark.png.", req: true), project, ToolCatalog.waitId], .mutating, timeout: 3000),
        makeTool("store_frame", "Frame screenshot", .mobile,
             "Makes a marketing image at the exact App Store pixel size: solid background, a caption that shrinks to fit, and the screenshot in a rounded device frame. No alpha. Warns when the caption overflows (the file is still written). device is a class id (iphone-6.9, iphone-6.3, ipad-13, ipad-11) or a simulator name. Fast, no external tools.",
             [str("input", "Path of the screenshot PNG.", req: true), str("caption", "Caption text, ideally under 40 characters.", req: true),
              str("background_hex", "Background color such as #101820.", req: true), str("device", "Class id or simulator name.", req: true),
              str("output", "Output path. Default: framed/ next to the input.")], .mutating, timeout: 60),
        makeTool("app_preview_make", "Make App Preview", .mobile,
             "Cuts an App Store App Preview from a screen recording with ffmpeg (heavy job): trims start_s to end_s (15 to 30 s), scales and pads to the device's preview size, 30 fps H.264 with a silent AAC track. Needs ffmpeg. Preview sizes are not checked against Apple's latest spec. Takes about as long as the clip. If the heavy-job lock is busy it returns queued with a waitId and keeps your place; you will get a message when the slot is yours, then call again with the same arguments and that waitId. Do not call again or check system_status before that message.",
             [str("recording", "Path of the recording, such as from sim_record_stop.", req: true), num("start_s", "Trim start in seconds.", req: true),
              num("end_s", "Trim end in seconds.", req: true), str("device", "Class id (iphone-6.9, ipad-13, ...) or simulator name.", req: true),
              bool("landscape", "Landscape output size."), str("output", "Output .mp4 path. Default under .joiner/store/previews."), project,
              ToolCatalog.waitId],
             .mutating, timeout: 1000),
    ]
}
