import Foundation
import JoinerProtocol

// MARK: - Schema DSL

struct Param: Sendable {
    let name: String
    let schema: JSONValue
    let required: Bool
}

func prop(_ type: String, _ name: String, _ desc: String, req: Bool, extra: [String: JSONValue] = [:]) -> Param {
    var o: [String: JSONValue] = ["type": .string(type), "description": .string(desc)]
    for (k, v) in extra { o[k] = v }
    return Param(name: name, schema: .object(o), required: req)
}

func str(_ n: String, _ d: String, req: Bool = false, oneOf: [String]? = nil) -> Param {
    prop("string", n, d, req: req, extra: oneOf.map { ["enum": .array($0.map(JSONValue.string))] } ?? [:])
}
func int(_ n: String, _ d: String, req: Bool = false) -> Param { prop("integer", n, d, req: req) }
func num(_ n: String, _ d: String, req: Bool = false) -> Param { prop("number", n, d, req: req) }
func bool(_ n: String, _ d: String, req: Bool = false) -> Param { prop("boolean", n, d, req: req) }
func strs(_ n: String, _ d: String, req: Bool = false) -> Param {
    prop("array", n, d, req: req, extra: ["items": .object(["type": .string("string")])])
}

func obj(_ ps: [Param]) -> JSONValue {
    var o: [String: JSONValue] = [
        "type": .string("object"),
        "properties": .object(Dictionary(uniqueKeysWithValues: ps.map { ($0.name, $0.schema) })),
    ]
    let req = ps.filter(\.required).map(\.name)
    if !req.isEmpty { o["required"] = .array(req.map(JSONValue.string)) }
    return .object(o)
}

func makeTool(
    _ name: String, _ title: String, _ group: ToolGroup, _ desc: String, _ ps: [Param] = [],
    _ ann: ToolAnnotations = .mutating, timeout: Double = 120
) -> ToolDefinition {
    ToolDefinition(name: name, title: title, description: desc, group: group, inputSchema: obj(ps),
                   annotations: ann, timeoutSeconds: timeout)
}

// MARK: - Catalog

public enum ToolCatalog {
    public static let all: [ToolDefinition] = (system + ios + android + xcode + browser + appStore + joiner
        + coordination + storeStudio + appDevExtra + browserExtra + workspace + computerUse + buildHosts + phone).map(decorated).map(withForce).map(withSettle)

    /// The `waitId` parameter of the tools that wait for the heavy-job lock in slices.
    static let waitId = str("waitId", "The waitId from an earlier queued reply of this tool or from the slot-granted message. Takes up that place instead of joining the line again.")

    /// Tools that refuse a device another agent holds unless `force` is true (the router's holder check).
    static let holderCheckedTools: Set<String> = [
        "sim_shutdown", "sim_install", "sim_launch", "sim_terminate", "sim_open_url", "sim_screenshot", "sim_record_start",
        "sim_record_stop", "sim_type", "sim_swipe", "sim_status_bar", "sim_rotate", "sim_fold", "sim_dynamic_type", "sim_push",
        "sim_location", "sim_privacy", "sim_home", "sim_mode",
        "emu_shutdown", "emu_install", "emu_launch", "emu_screenshot", "emu_type", "emu_swipe", "emu_key", "emu_open_url",
        "emu_snapshot", "emu_animations", "emu_rotate", "emu_record",
        "ui_tree", "ui_tap", "ui_type", "ui_wait_for", "ui_assert", "app_logs", "device_appearance", "crash_list", "crash_read",
        "perf_trace", "flow_run", "flow_record", "store_capture", "proof_sheet", "xcode_build", "xcode_test",
    ]
    static let force = bool("force", "Act on a device another agent holds. Only when the user or your coordinator asked for it; otherwise the call is refused and names the holder.")

    /// Adds `force` to the tools in `holderCheckedTools`.
    static func withForce(_ t: ToolDefinition) -> ToolDefinition {
        guard holderCheckedTools.contains(t.name), case .object(var schema) = t.inputSchema,
              case .object(var props)? = schema["properties"] else { return t }
        props[force.name] = force.schema
        schema["properties"] = .object(props)
        var out = t
        out.inputSchema = .object(schema)
        return out
    }

    /// Actions that wait for the screen and return what changed (ui_tap and ui_type name `settle` themselves).
    static let settlingTools: Set<String> = ["sim_type", "sim_swipe", "sim_open_url", "emu_type", "emu_swipe", "emu_key", "emu_open_url"]

    static func withSettle(_ t: ToolDefinition) -> ToolDefinition {
        guard settlingTools.contains(t.name), case .object(var schema) = t.inputSchema,
              case .object(var props)? = schema["properties"] else { return t }
        props[settle.name] = settle.schema
        schema["properties"] = .object(props)
        var out = t
        out.inputSchema = .object(schema)
        out.description += " Returns what changed on screen."
        out.timeoutSeconds = max(t.timeoutSeconds, 60)
        return out
    }

    /// Output schemas for list results and result-size hints for large ones, kept in one place.
    static func decorated(_ t: ToolDefinition) -> ToolDefinition {
        switch t.name {
        case "sim_list":
            return t.output(listOutput("simulators", item: ["udid": "string", "name": "string", "runtime": "string", "state": "string",
                                                            "mode": "string"],
                                       required: ["udid", "name", "state"]))
        case "emu_list":
            return t.output(listOutput("running", item: ["serial": "string", "state": "string", "model": "string", "emulator": "boolean"],
                                       required: ["serial", "state"],
                                       extra: ["avds": .object(["type": .string("array"), "items": .object(["type": .string("string")])])]))
        case "asc_apps":
            return t.output(listOutput("apps", item: ["id": "string", "name": "string", "bundleId": "string", "primaryLocale": "string"],
                                       required: ["id", "name", "bundleId"]))
        case "asc_builds":
            return t.output(listOutput("builds", item: ["id": "string", "version": "string", "processingState": "string",
                                                        "uploadedDate": "string", "expired": "boolean"],
                                       required: ["id", "version", "processingState"]))
        case "browser_tabs":
            return t.output(listOutput("tabs", item: ["id": "integer", "url": "string", "title": "string", "active": "boolean"],
                                       required: ["id", "url", "active"]))
        case "peers_list":
            return t.output(listOutput("peers", item: ["id": "string", "title": "string", "harness": "string", "state": "string",
                                                       "you": "boolean", "coordinator": "boolean", "doing": "string",
                                                       "task": "object", "claims": "array", "device": "string", "heavyJob": "string",
                                                       "branch": "string", "changes": "object"],
                                       required: ["id", "title", "harness", "state"]))
        case "task_list":
            return t.output(listOutput("tasks", item: ["number": "integer", "title": "string", "status": "string",
                                                       "blockedBy": "array", "assignee": "string", "note": "string"],
                                       required: ["number", "title", "status"]))
        // Screenshots are base64 images; Claude Code would otherwise save big ones to a file.
        case "sim_screenshot", "emu_screenshot", "browser_screenshot", "cu_screenshot", "phone_screenshot", "proof_sheet": return t.maxResultChars(2_000_000)
        case "perf_trace", "browser_trace", "crash_read", "browser_snapshot", "ui_tree", "cu_snapshot", "phone_tree": return t.maxResultChars(200_000)
        default: return t
        }
    }

    public static func tool(named name: String) -> ToolDefinition? { byName[name] }

    private static let byName: [String: ToolDefinition] = Dictionary(all.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })

    /// Tools visible to a session whose project enabled `tools`. System and joiner groups are always included.
    public static func filtered(for tools: [ToolKind]) -> [ToolDefinition] {
        let enabled = Set(tools)
        return all.filter { def in
            let kinds = def.group.enablingKinds
            return kinds.isEmpty || kinds.contains(where: enabled.contains)
        }
    }

    /// The tools one session can call: its project's toggles (nil means all), its role, and what this
    /// Mac has installed.
    public static func session(tools kinds: [ToolKind]?, coordinator: Bool, host: HostCapabilities = .assumeAll) -> [ToolDefinition] {
        let hidden = host.unavailableGroups
        var tools = kinds.map { filtered(for: $0) } ?? all
        // Every worker can boot, list, switch and shut down simulators, whatever its project's toggles say,
        // so a script or test never needs a stock `simctl boot`. Coordinators don't run devices.
        if !coordinator, kinds != nil {
            let have = Set(tools.map(\.name))
            let missing = alwaysOnSimTools.subtracting(have)
            if !missing.isEmpty { tools = all.filter { have.contains($0.name) || missing.contains($0.name) } }
        }
        return visible(tools, coordinator: coordinator).filter { !hidden.contains($0.group) }
    }

    /// The simulator tools slim simulators depend on, on for every worker in every project. Cheap to list,
    /// and gated by the device lease.
    public static let alwaysOnSimTools: Set<String> = ["sim_list", "sim_boot", "sim_shutdown", "sim_mode"]

    // Shared parameter blocks.
    private static let udid = str("udid", "Simulator UDID from sim_list. Omit to use the simulator you booted, else the only booted one no other agent holds.")
    private static let simMode = str("mode", "slim, stock or auto (default: the project's setting, normally slim).", oneOf: ["auto", "slim", "stock"])
    private static let simKeep = strs("keep", "With slim: what to keep on, as needs (push, storekit, icloud, universal-links, health, widgets, siri, spotlight) or simslim categories.")
    private static let serial = str("serial", "Emulator serial from emu_list (for example emulator-5554). Omit to use the emulator you booted, else the only running one no other agent holds.")
    private static let project = [
        str("project", "Path to the .xcodeproj or .xcworkspace. Omit to auto-detect in the project root."),
        str("scheme", "Scheme name from xcode_schemes.", req: true),
    ]
    private static let appID = str("appId", "App Store Connect app id from asc_apps.", req: true)

    // MARK: system

    static let system: [ToolDefinition] = [
        makeTool("system_status", "Machine status", .system,
             "Returns RAM, CPU, swap, free disk, thermal state, booted simulators/emulators, running heavy jobs and a verdict (ok, busy or hold) with a reason. Check it once before a device boot or heavy work. Never call it to watch the build slot: when you are queued, you get a message when the slot is yours.",
             [], .readOnlyTool, timeout: 15),
        makeTool("wait_for_resources", "Wait for resources", .system,
             "Waits up to about 90 s for a device lease (kind device) or for memory, heat or disk to allow heavy work (kind heavy_job). To take the build slot, call heavy_job_begin instead. For heavy_job, call it once: if it returns queued, your place is kept and you will get a message when the slot is free. Do other work or end your turn; do not call it again and do not check system_status.",
             [str("kind", "What you need: heavy_job (build, encode, tests) or device (simulator/emulator lease).", req: true, oneOf: ["heavy_job", "device"]),
              int("timeoutSeconds", "Give up after this many seconds in total, across calls. Default 600, max 7200."),
              str("waitId", "The waitId from a queued result. Not needed: your place is kept.")],
             .readOnlyTool, timeout: 150),
        makeTool("heavy_job_begin", "Begin heavy job", .system,
             "Takes a place in the build pool for a long manual job (gradle, ffmpeg, archive); xcode_build and xcode_test take it themselves. Call it once. If the slot is free within about 90 s it returns a jobId. Otherwise it returns queued with your position: your place is kept and you will get a message with the jobId when the slot is yours. Do other work or end your turn; do not call it again and do not check system_status. When the job ends, even on failure, call heavy_job_end with the jobId.",
             [str("label", "Short description shown in the app, such as 'ffmpeg 4K encode'.", req: true),
              int("timeoutSeconds", "Max seconds to wait in total, across calls. Default 3600."),
              str("waitId", "The waitId from a queued result. Not needed: your place is kept."),
              int("expected_minutes", "About how long you'll hold it. Others waiting see it; a slot held far past it is freed."),
              str("weight", "light (SwiftPM target build, filtered tests), standard (default: app builds and tests, UI tests too), or exclusive (archives, Gradle, ffmpeg, Blender, local ML): runs alone.",
                  oneOf: ["light", "standard", "exclusive"])],
             .mutating, timeout: 150),
        makeTool("heavy_job_end", "End heavy job", .system,
             "Releases the lock taken by heavy_job_begin. Always call it when the job finishes or fails. Safe to call twice.",
             [str("jobId", "The jobId from heavy_job_begin or its message, or the waitId of a queued request to leave the line.", req: true)], .idempotentMutating, timeout: 15),
    ]

    // MARK: iOS simulator

    static let ios: [ToolDefinition] = [
        makeTool("sim_list", "List simulators", .iosSimulator,
             "Lists iOS simulators with udid, name, runtime and state (Booted or Shutdown). Use it to pick a udid. Small output; filter with bootedOnly to save tokens.",
             [bool("bootedOnly", "Only return booted simulators.")], .readOnlyTool, timeout: 30),
        makeTool("sim_boot", "Boot simulator", .iosSimulator,
             "Boots a simulator under a device lease (iOS and Android share the cap: two, or more as memory allows). Boots slim by default: unused services off, about 0.8 GB instead of 2.6, keeping what the project needs. Pass mode stock for push, StoreKit, iCloud, widgets or Siri it can't detect, or keep with those ids. JoinerCode also slims simulators booted any other way. In scripts run `joiner sim boot <udid>`; a script that needs stock calls sim_mode with mode stock first. Shut down with sim_shutdown when done.",
             [str("udid", "Simulator UDID from sim_list.", req: true), simMode, simKeep], .idempotentMutating, timeout: 240),
        makeTool("sim_shutdown", "Shut down simulator", .iosSimulator,
             "Shuts a simulator down and frees its device lease. Call it as soon as you finish testing; idle devices also time out on their own.",
             [str("udid", "Simulator UDID. Use 'all' to shut every simulator down.", req: true)], .idempotentMutating, timeout: 60),
        makeTool("sim_install", "Install app", .iosSimulator,
             "Installs a built .app bundle on a booted simulator, replacing any previous install. Use the product path reported by xcode_build. On a slim simulator it first turns on what the project needs (push, StoreKit, ...) and says so.",
             [udid, str("appPath", "Absolute path to the .app bundle.", req: true)], .idempotentMutating, timeout: 120),
        makeTool("sim_launch", "Launch app", .iosSimulator,
             "Launches an installed app by bundle id and returns its pid. Relaunches if already running when terminateRunning is true. On a slim simulator it first turns on what the project needs.",
             [udid, str("bundleId", "App bundle identifier.", req: true),
              strs("args", "Launch arguments passed to the app."),
              bool("terminateRunning", "Kill a running instance first. Default false.")], .mutating, timeout: 60),
        makeTool("sim_terminate", "Terminate app", .iosSimulator,
             "Stops a running app by bundle id. No error if it is not running.",
             [udid, str("bundleId", "App bundle identifier.", req: true)], .idempotentMutating, timeout: 30),
        makeTool("sim_open_url", "Open URL", .iosSimulator,
             "Opens a URL or deep link in the simulator, which routes to the app that handles the scheme. Use it to test universal links and URL schemes.",
             [udid, str("url", "URL to open, such as myapp://item/42 or https://example.com.", req: true)], .mutating, timeout: 30),
        makeTool("sim_screenshot", "Simulator screenshot", .iosSimulator,
             "Captures the simulator screen as an image, downscaled to save tokens unless fullSize is true. Use it to judge layout and color; use ui_tree to find tap targets and read text. On the iPhone Duo it captures whichever screen is on (the inner one when open); screen picks one.",
             [udid, bool("fullSize", "Return native resolution instead of the downscaled image."),
              str("screen", "iPhone Duo only: auto (the one that is on), inner or outer.", oneOf: ["auto", "inner", "outer"]),
              str("savePath", "Also save the PNG to this absolute path.")], .readOnlyTool, timeout: 30),
        makeTool("sim_record_start", "Start recording", .iosSimulator,
             "Starts recording the simulator screen to an mp4. Only one recording per simulator. Stop it with sim_record_stop. Recording adds CPU load; keep clips short.",
             [udid, str("path", "Absolute output path ending in .mp4. Default is a temp file.")], .mutating, timeout: 30),
        makeTool("sim_record_stop", "Stop recording", .iosSimulator,
             "Stops the recording and returns the file path and duration. Does nothing if no recording is running.",
             [udid], .idempotentMutating, timeout: 60),
        makeTool("sim_type", "Type text", .iosSimulator,
             "Types text into the focused field of the simulator. Tap the field first. Use pressReturn to submit.",
             [udid, str("text", "Text to type.", req: true), bool("pressReturn", "Press Return afterwards.")], .mutating, timeout: 30),
        makeTool("sim_swipe", "Swipe", .iosSimulator,
             "Swipes between two points (points, not pixels) or in a direction from the screen center. Use for scrolling and paging.",
             [udid, str("direction", "Swipe direction from the center.", oneOf: ["up", "down", "left", "right"]),
              num("fromX", "Start X."), num("fromY", "Start Y."), num("toX", "End X."), num("toY", "End Y."),
              num("durationSeconds", "Gesture duration. Default 0.3.")], .mutating, timeout: 30),
        makeTool("sim_rotate", "Rotate simulator", .iosSimulator,
             "Rotates the simulator to an orientation, or a quarter turn left or right. Screenshots come back upright. Portrait-only apps stay as they are. For the folding iPhone Duo use sim_fold.",
             [udid, str("orientation", "Orientation to set.", oneOf: DeviceOrientation.allCases.map(\.rawValue)),
              str("direction", "Quarter turn from the current orientation.", oneOf: ["left", "right"])], .idempotentMutating, timeout: 45),
        makeTool("sim_fold", "Fold simulator", .iosSimulator,
             "Folds a folding iPhone Duo simulator: pose closed (outer screen), half_open (90 degrees), open (inner screen) or toggle, or hinge_degrees 1 to 179 for any angle. With neither it reports the current state. Works headless, no Simulator window needed; the result is read back from the screens. Apps see it through SwiftUI's onHingeChange. sim_screenshot then captures the screen that is on. Scripts: `joiner sim fold <udid> open`. Fails on phones that do not fold (checked by device type, not name).",
             [udid, str("pose", "closed, half_open, open or toggle (folded and unfolded also work)."),
              num("hinge_degrees", "Hinge angle, 1 to 179. Alone or with half_open.")], .mutating, timeout: 60),
        makeTool("sim_status_bar", "Status bar override", .iosSimulator,
             "Overrides the status bar for clean App Store screenshots: 9:41, full battery, full Wi-Fi and cellular bars, no carrier name. Pass clear true to restore the real status bar.",
             [udid, bool("clear", "Remove the override.")], .idempotentMutating, timeout: 30),
        makeTool("sim_dynamic_type", "Dynamic Type size", .iosSimulator,
             "Sets the system text size to test layout at small and accessibility sizes.",
             [udid, str("size", "Content size category.", req: true,
                        oneOf: ["extra-small", "small", "medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large",
                                "accessibility-medium", "accessibility-large", "accessibility-extra-large",
                                "accessibility-extra-extra-large", "accessibility-extra-extra-extra-large"])],
             .idempotentMutating, timeout: 30),
        makeTool("sim_push", "Send push notification", .iosSimulator,
             "Delivers a simulated push notification payload to an app. The payload must be valid APNs JSON with an aps key.",
             [udid, str("bundleId", "Target app bundle id.", req: true),
              str("payloadJSON", "APNs payload as a JSON string, such as {\"aps\":{\"alert\":\"Hi\"}}.", req: true)], .mutating, timeout: 30),
        makeTool("sim_location", "Set location", .iosSimulator,
             "Sets the simulated GPS location, or clears it when clear is true.",
             [udid, num("latitude", "Latitude in degrees."), num("longitude", "Longitude in degrees."),
              bool("clear", "Remove the simulated location.")], .idempotentMutating, timeout: 30),
        makeTool("sim_mode", "Slim or stock simulator", .iosSimulator,
             "Shows whether each booted simulator is slim (simslim turned unneeded services off) or stock, what it keeps on and its memory, plus the project's setting and needs. With udid and mode it switches a booted one (a full switch reboots it, about 10 s); keep turns categories on live with no reboot. Use stock when a feature misbehaves on slim: push, StoreKit, iCloud, universal links, HealthKit, widgets, Live Activities, Siri, Spotlight.",
             [str("udid", "Booted simulator to switch. Omit to only report."), simMode, simKeep,
              str("setting", "Save the project's mode: auto, slim or stock.", oneOf: ["auto", "slim", "stock"]),
              strs("needs", "Save the project's needs (replaces the list), such as push, storekit, icloud."),
              str("project", "Project folder. Default: your working directory."),
              bool("json", "Reply with JSON instead of text.")], .idempotentMutating, timeout: 120),
        makeTool("sim_privacy", "Privacy permission", .iosSimulator,
             "Grants, revokes or resets a privacy permission for an app so you can skip or test permission prompts.",
             [udid, str("action", "grant, revoke or reset.", req: true, oneOf: ["grant", "revoke", "reset"]),
              str("service", "Service such as photos, camera, microphone, location, contacts, calendar, notifications, or all.", req: true),
              str("bundleId", "App bundle id. Optional for reset all.")], .idempotentMutating, timeout: 30),
    ]

    // MARK: android

    static let android: [ToolDefinition] = [
        makeTool("emu_list", "List emulators", .android,
             "Lists Android AVDs (available) and running emulators with serial, name and boot state. Use it to pick an avd or serial.",
             [], .readOnlyTool, timeout: 30),
        makeTool("emu_boot", "Boot emulator", .android,
             "Starts an Android emulator (1.5 GB or more, 20 to 90 seconds) under a device lease. To check a screen or flow use emu_run_apk instead; boot one for what need lists. Shut it down with emu_shutdown when finished.",
             [str("avd", "AVD name from emu_list.", req: true), bool("coldBoot", "Skip the quickboot snapshot."),
              str("need", "Why apksim won't do.", oneOf: ["play_services", "camera", "store_screenshots", "instrumented_tests", "adb_scripts", "android_version", "other"]),
              bool("headless", "Run without a window. Default true.")], .idempotentMutating, timeout: 420),
        makeTool("emu_run_apk", "Run APK without emulator", .android,
             "First choice for checking an Android screen or flow: runs one APK with apksim (experimental Android 17 runtime), no emulator or lease, about 0.3 GB, opens in seconds. Returns a serial, apksim:<package>, for the emu_* and ui_* tools and app_logs. Apps with billing or Firebase are fine to look at; purchases, Google sign-in, maps, camera and doubtful results need emu_boot. Call again after a rebuild (data is kept unless fresh). Stop with emu_shutdown.",
             [str("apkPath", "Absolute path to the .apk.", req: true),
              bool("window", "Show the app in a window on the Mac. Default false (headless)."),
              bool("fresh", "Wipe the app's data first."),
              str("profile", "Device profile. Default phone.", oneOf: ["phone", "phone-small", "foldable", "tablet", "tv", "wear", "auto"]),
              str("instance", "Data sandbox name. Default the package name; use another to run two copies.")],
             .mutating, timeout: 150),
        makeTool("emu_shutdown", "Shut down emulator", .android,
             "Stops a running emulator and frees its device lease, or an emu_run_apk app.",
             [serial], .idempotentMutating, timeout: 60),
        makeTool("emu_install", "Install APK", .android,
             "Installs an APK on the emulator, replacing the existing install and keeping data (adb install -r).",
             [serial, str("apkPath", "Absolute path to the .apk.", req: true), bool("grantPermissions", "Grant all runtime permissions on install.")],
             .idempotentMutating, timeout: 120),
        makeTool("emu_launch", "Launch app", .android,
             "Launches an app by package name (main launcher activity) or by explicit activity.",
             [serial, str("package", "Application id, such as com.example.app.", req: true), str("activity", "Optional activity class.")],
             .mutating, timeout: 45),
        makeTool("emu_screenshot", "Emulator screenshot", .android,
             "Captures the emulator screen and returns it as an image, downscaled unless fullSize is true.",
             [serial, bool("fullSize", "Return native resolution."), str("savePath", "Also save the PNG here.")], .readOnlyTool, timeout: 30),
        makeTool("emu_type", "Type text", .android,
             "Types text into the focused field. Tap the field first.",
             [serial, str("text", "Text to type.", req: true)], .mutating, timeout: 30),
        makeTool("emu_swipe", "Swipe", .android,
             "Swipes between two pixel points, or in a direction from the screen center.",
             [serial, str("direction", "Direction from the center.", oneOf: ["up", "down", "left", "right"]),
              int("fromX", "Start X."), int("fromY", "Start Y."), int("toX", "End X."), int("toY", "End Y."),
              int("durationMs", "Gesture duration. Default 300.")], .mutating, timeout: 30),
        makeTool("emu_key", "Press key", .android,
             "Sends a hardware key: back, home, enter, recents, menu, power, volume_up, volume_down, tab, delete, or a raw KEYCODE_ name.",
             [serial, str("key", "Key name.", req: true)], .mutating, timeout: 20),
        makeTool("emu_open_url", "Open URL", .android,
             "Opens a URL or deep link via an ACTION_VIEW intent, routing to the app that handles it.",
             [serial, str("url", "URL or deep link.", req: true)], .mutating, timeout: 30),
    ]

    // MARK: xcode

    static let xcode: [ToolDefinition] = [
        makeTool("xcode_schemes", "List schemes", .xcode,
             "Lists the schemes, targets and configurations of an Xcode project or workspace. Run it before xcode_build if you do not know the scheme name.",
             [str("project", "Path to the .xcodeproj or .xcworkspace. Omit to auto-detect in the project root.")], .readOnlyTool, timeout: 60),
        makeTool("xcode_build", "Build", .xcode,
             "Builds a scheme with xcodebuild under the heavy-job lock (waits if another build runs; heavy, uses several GB of RAM). Returns success, the product path, and structured diagnostics (file, line, severity, message) instead of raw logs. Check system_status first on a busy Mac. If the heavy-job lock is busy it returns queued with a waitId and keeps your place; you will get a message when the slot is yours, then call again with the same arguments and that waitId. Do not call again or check system_status before that message.",
             project + [str("destination", "xcodebuild destination, such as 'platform=iOS Simulator,name=iPhone 16'. Default is a generic iOS Simulator build."),
                        str("configuration", "Build configuration. Default Debug."), bool("clean", "Clean before building."),
                        int("maxDiagnostics", "Cap on diagnostics returned. Default 50."), waitId],
             .idempotentMutating, timeout: 2400),
        makeTool("xcode_test", "Run tests", .xcode,
             "Runs a scheme's tests under the heavy-job lock and returns pass and fail counts plus structured failures (test name, file, line, message). Heavy: boots a simulator if needed. Use onlyTesting to run a subset. If the heavy-job lock is busy it returns queued with a waitId and keeps your place; you will get a message when the slot is yours, then call again with the same arguments and that waitId. Do not call again or check system_status before that message.",
             project + [str("destination", "xcodebuild destination. Default is your own simulator (the one you booted)."),
                        str("udid", "Run on this simulator instead of your own. Another agent's needs force."),
                        strs("onlyTesting", "Test identifiers such as 'MyTests/testLogin'."), int("maxDiagnostics", "Cap on failures returned. Default 50."), waitId],
             .idempotentMutating, timeout: 3000),
    ]

    // MARK: browser

    private static let tab = int("tabId", "Tab id. Omit for the active tab.")

    static let browser: [ToolDefinition] = [
        makeTool("browser_open", "Open URL", .browser,
             "Navigates this agent's own Chrome context to a URL and waits for load and network idle. Only localhost, 127.0.0.1, *.local and the project's preview URL load unless the user approves more through allow_origin. Returns the final URL and title. Follow with browser_snapshot.",
             [str("url", "Absolute URL to load.", req: true), bool("newTab", "Open in a new tab."), tab, BrowserParams.allowOrigin, BrowserParams.profile], .mutating, timeout: 60),
        makeTool("browser_click", "Click", .browser,
             "Clicks an element by ref from browser_snapshot, CSS selector, or visible text. Prefer ref. Fails with a list of candidates if the target is ambiguous.",
             [str("ref", "Element ref from browser_snapshot, such as e12."), str("selector", "CSS selector."),
              str("text", "Visible text to match."), bool("double", "Double click."), tab, BrowserParams.allowOrigin], .mutating, timeout: 30),
        makeTool("browser_fill", "Fill field", .browser,
             "Sets the value of an input, textarea or select, firing input and change events. Target by ref, selector or label.",
             [str("value", "Value to set.", req: true), str("ref", "Element ref from browser_snapshot."), str("selector", "CSS selector."),
              str("label", "Field label text."), bool("submit", "Press Enter afterwards."), tab], .mutating, timeout: 30),
        makeTool("browser_press", "Press key", .browser,
             "Sends a key press (Enter, Escape, Tab, ArrowDown, a, Meta+a) to the focused element or a target.",
             [str("key", "Key or chord.", req: true), str("ref", "Optional element ref to focus first."), tab], .mutating, timeout: 30),
        makeTool("browser_scroll", "Scroll", .browser,
             "Scrolls the page or an element by direction, or scrolls an element into view.",
             [str("direction", "up, down, left or right.", oneOf: ["up", "down", "left", "right"]), int("amount", "Pixels. Default one viewport."),
              str("ref", "Scroll this element into view."), tab], .mutating, timeout: 30),
        makeTool("browser_screenshot", "Browser screenshot", .browser,
             "Captures the visible viewport (or the full page) as an image, downscaled to keep tokens low. Use browser_snapshot for structure and text; use this for visual checks.",
             [bool("fullPage", "Capture the whole scrollable page."), str("ref", "Capture just this element."),
              bool("ifChanged", "Return the text 'unchanged' instead of an image when the screenshot matches the previous one."),
              int("maxWidth", "Maximum image width in pixels. Default 1280."), tab], .readOnlyTool, timeout: 45),
        makeTool("browser_snapshot", "Page snapshot", .browser,
             "Returns a compact accessibility-style outline of the page: roles, names, values and refs (e1, e2...) usable by browser_click and browser_fill. Far cheaper than a screenshot for reading and acting on a page. Refs are valid until the next navigation.",
             [bool("interactiveOnly", "Only links, buttons and form controls."), str("selector", "Limit to this subtree."),
              str("ref", "Limit to this ref's subtree."), int("maxChars", "Cap on output size. Default 15000."),
              bool("delta", "Return only lines that changed since the last full snapshot of this tab."),
              str("detail", "concise (default) or full: longer names and text, and a 60000 character default cap.", oneOf: ["concise", "full"]), tab],
             .readOnlyTool, timeout: 30),
        makeTool("browser_console", "Console messages", .browser,
             "Returns console messages and uncaught errors captured since the page loaded, newest last.",
             [str("level", "Minimum level.", oneOf: ["log", "info", "warn", "error"]), int("maxLines", "Cap. Default 100."),
              bool("clear", "Clear after reading."), tab], .readOnlyTool, timeout: 20),
        makeTool("browser_network", "Network requests", .browser,
             "Returns fetch and XHR requests captured since the page loaded: method, url, status, duration and size. Set includeBodies for small response bodies.",
             [str("urlContains", "Only requests whose URL contains this."), bool("failedOnly", "Only failed or 4xx/5xx requests."),
              bool("includeBodies", "Include truncated response bodies."), int("maxEntries", "Cap. Default 50."), bool("clear", "Clear after reading."), tab],
             .readOnlyTool, timeout: 20),
        makeTool("browser_eval", "Evaluate JavaScript", .browser,
             "Runs a JavaScript expression in the page and returns the JSON-serializable result. Runs with the human's session cookies, so avoid state-changing calls unless asked.",
             [str("expression", "JavaScript expression or function body that returns a value.", req: true), tab], .mutating, timeout: 45),
        makeTool("browser_viewport", "Set viewport", .browser,
             "Resizes the browser viewport to a preset (phone 390x844, tablet 820x1180, desktop 1440x900) or custom size, for responsive checks.",
             [str("preset", "Preset name.", oneOf: ["phone", "tablet", "desktop"]), int("width", "Custom width in CSS pixels."),
              int("height", "Custom height in CSS pixels."), tab], .idempotentMutating, timeout: 20),
        makeTool("browser_wait_for", "Wait for", .browser,
             "Waits until text appears, text disappears, a selector exists, or the page is idle. Returns when met or fails on timeout. Use after clicks that trigger loading instead of guessing sleeps.",
             [str("text", "Wait for this text to appear."), str("textGone", "Wait for this text to disappear."),
              str("selector", "Wait for this CSS selector to exist."), str("url", "Wait for the URL to contain this."), bool("networkIdle", "Wait for network idle."),
              int("timeoutSeconds", "Default 15, max 120."), tab], .readOnlyTool, timeout: 150),
    ]

    // MARK: app store

    static let appStore: [ToolDefinition] = [
        makeTool("asc_apps", "List apps", .appStore,
             "Lists apps in the connected App Store Connect account with id, name, bundle id and platforms.", [], .readOnlyTool, timeout: 45),
        makeTool("asc_builds", "List builds", .appStore,
             "Lists recent builds of an app with version, build number, processing state and expiry. Use it to see whether an upload finished processing.",
             [appID, int("limit", "Max builds. Default 10.")], .readOnlyTool, timeout: 45),
        makeTool("asc_testflight_add", "Add to TestFlight", .appStore,
             "Adds a processed build to a TestFlight beta group so testers get it. Fails if the build is still processing.",
             [appID, str("buildId", "Build id from asc_builds.", req: true), str("group", "Beta group name.", req: true)],
             .idempotentMutating, timeout: 60),
        makeTool("asc_listing_get", "Get listing", .appStore,
             "Returns the editable App Store listing for a locale: name, subtitle, keywords, promotional text, description and what's new.",
             [appID, str("locale", "Locale such as en-US. Default is the primary locale.")], .readOnlyTool, timeout: 45),
        makeTool("asc_listing_update", "Update listing", .appStore,
             "Changes listing fields on the live App Store Connect record. Destructive: it overwrites existing text. Requires confirm true. Run listing_lint first and read the current text with asc_listing_get.",
             [appID, str("locale", "Locale such as en-US.", req: true), str("name", "App name (30 chars)."), str("subtitle", "Subtitle (30 chars)."),
              str("keywords", "Comma-separated keywords (100 chars)."), str("promotionalText", "Promotional text (170 chars)."),
              str("description", "Description (4000 chars)."), str("whatsNew", "What's new text (4000 chars)."),
              bool("confirm", "Must be true to apply the change.", req: true)], .destructiveTool, timeout: 60),
        makeTool("asc_reviews", "Customer reviews", .appStore,
             "Recent customer reviews with rating, title, body, territory and date. maxRating 2 focuses on complaints; territory narrows to one store.",
             [appID, int("limit", "Max reviews. Default 20."), int("maxRating", "Only reviews at or below this star rating."),
              str("territory", "Territory code such as USA.")], .readOnlyTool, timeout: 45),
        makeTool("listing_lint", "Lint listing", .appStore,
             "Checks listing text against App Store limits and rules: length, duplicate keywords, banned terms, price or competitor mentions. Works on text you pass in, or on the live listing. No network writes.",
             [appID, str("locale", "Locale to lint."), str("name", "Candidate name."), str("subtitle", "Candidate subtitle."),
              str("keywords", "Candidate keywords."), str("description", "Candidate description."), str("promotionalText", "Candidate promotional text.")],
             .readOnlyTool, timeout: 45),
        makeTool("screenshot_plan", "Screenshot plan", .appStore,
             "Lists the required App Store screenshot sizes and a shot list for a platform, marking which files in directory already fill each slot. Plan captures with store_capture.",
             [str("platform", "ios or android.", req: true, oneOf: ["ios", "android"]), str("directory", "Folder of captured screenshots to check against the plan.")],
             .readOnlyTool, timeout: 45),
        makeTool("listing_preview", "Preview listing", .appStore,
             "Renders the App Store product page preview in the Mac app from the given text and screenshots so the human can review it. Does not touch App Store Connect.",
             [appID, str("locale", "Locale to preview."), str("name", "Name."), str("subtitle", "Subtitle."), str("description", "Description."),
              strs("screenshotPaths", "Absolute paths of screenshots in display order.")], .readOnlyTool, timeout: 60),
    ]

    // MARK: joiner

    static let joiner: [ToolDefinition] = [
        makeTool("notify_user", "Notify user", .joiner,
             "Shows a notification on the Mac and phone. Only for finished long jobs or results the user is waiting on, never progress. choices add buttons, but only ask_user waits for an answer.",
             [str("title", "Short.", req: true), str("body", "One or two sentences."), strs("choices", "Button labels.")],
             .mutating, timeout: 30),
        makeTool("ask_user", "Ask user", .joiner,
             "Asks the human a question and waits for the answer from their Mac or phone. Use when blocked on a decision only they can make. Returns the label or typed text. Each call waits about 95 s at most, then returns still_waiting and an attentionId; the question stays up, so call again with just attentionId. After timeoutSeconds it returns timed_out.",
             [str("question", "Self-contained. Not needed with attentionId.", req: false),
              str("attentionId", "From still_waiting.", req: false),
              str("pageId", "page_save id to show with it.", req: false),
              prop("array", "options", "Answer choices as objects with id and label.", req: false,
                   extra: ["items": .object(["type": .string("object"), "properties": .object(["id": .object(["type": .string("string")]), "label": .object(["type": .string("string")])]), "required": .array([.string("id"), .string("label")])])]),
              bool("allowText", "Also allow typed text."), int("timeoutSeconds", "Default 1800, max 86400.")],
             .mutating, timeout: 130),
        makeTool("page_save", "Save to Showcase", .joiner,
             "Puts a plan, preview, report or screenshots in the owner's Showcase, on their Mac and phone. Use it whenever they ask for one, and after each change. Give path, content or images. Returns an id and a link for your reply.",
             [str("path", "HTML or Markdown file."), str("content", "Or Markdown, or a whole HTML page."),
              strs("images", "Or pictures: \"path\" or \"path | caption\"."),
              str("title", "Title."), str("type", "plan, overview, preview, screenshots or report."),
              str("summary", "One line."), str("id", "Page to update.")],
             .idempotentMutating, timeout: 60),
        makeTool("page_list", "List Showcase", .joiner,
             "This project's saved pages with their ids and versions.", [], .readOnlyTool, timeout: 20),
        makeTool("page_read", "Read a saved page", .joiner,
             "A saved page's Markdown or HTML, pictures left out.",
             [str("id", "From page_save or page_list.", req: true), int("version", "An earlier version.")],
             .readOnlyTool, timeout: 20),
    ]
}
