import Foundation
import JoinerProtocol

/// When to offer a build Mac and what to say. JoinerCode never rewrites an agent's command: when this
/// Mac's heavy-job pool would make a job wait and a build Mac is free, the gate's reply says so and shows
/// the command to run there. Work that needs this Mac (archives, signing, uploads, simulators, devices)
/// is never offered.
public enum BuildHostRouting {
    /// Why `command` has to run on this Mac, or nil when a build Mac can take it.
    public static func staysLocalReason(_ command: String) -> String? {
        let lower = command.lowercased()
        let words = Set(lower.split(whereSeparator: { " \t\n;&|()'\"".contains($0) }).map(String.init))
        if words.contains("archive") || words.contains("-exportarchive") {
            return "archives and exports need this Mac's signing setup"
        }
        let signing = ["codesign", "notarytool", "altool", "productsign", "productbuild", "fastlane", "-allowprovisioningupdates",
                       "stapler"]
        if let w = signing.first(where: { words.contains($0) || lower.contains("xcrun \($0)") }) { return "\(w) needs this Mac's signing setup" }
        let devices = ["simctl", "emulator", "adb", "devicectl", "ios-deploy", "idevice_id", "ideviceinstaller", "maestro", "xctrace", "instruments"]
        if let w = devices.first(where: { words.contains($0) || lower.contains("/\($0) ") }) {
            return "\(w) works with simulators or devices on this Mac"
        }
        // A destination for a real device (not a simulator) needs signing and the device itself.
        for dest in destinations(lower) where dest.contains("platform=ios") || dest.contains("platform=watchos")
            || dest.contains("platform=tvos") || dest.contains("platform=visionos") {
            if !dest.contains("simulator") { return "device builds need this Mac's signing and devices" }
        }
        // Gradle tasks that install on or test against a device need the device here.
        if isGradle(words, lower), let t = words.first(where: { $0.hasPrefix("install") || $0.hasPrefix("connected")
            || $0.hasPrefix(":app:install") || $0.contains(":connected") || $0.contains(":install") }) {
            return "\(t) needs a device on this Mac"
        }
        if ["ffmpeg", "remotion", "whisper", "llama-cli"].contains(where: words.contains) { return "encodes and local models stay here" }
        return nil
    }

    /// `-destination` values in a command line.
    static func destinations(_ lower: String) -> [String] {
        var out: [String] = []
        var rest = Substring(lower)
        while let r = rest.range(of: "-destination") {
            rest = rest[r.upperBound...].drop { $0 == " " || $0 == "=" }
            let quote = rest.first == "'" || rest.first == "\"" ? rest.first : nil
            if let q = quote {
                rest = rest.dropFirst()
                let v = rest.prefix { $0 != q }
                out.append(String(v)); rest = rest.dropFirst(v.count)
            } else {
                let v = rest.prefix { $0 != " " }
                out.append(String(v)); rest = rest.dropFirst(v.count)
            }
        }
        return out
    }

    /// What `command` needs from a build computer: a tool, or a whole OS. Empty when anything can run it.
    public enum Need: Sendable, Hashable {
        /// Xcode, so a Mac.
        case xcode
        /// A tool the probe reports under `BuildHostHealth.tools`.
        case tool(String)
    }

    /// The tools a command line asks for, from the program names in it.
    public static func needs(_ command: String) -> Set<Need> {
        let lower = command.lowercased()
        let words = Set(lower.split(whereSeparator: { " \t\n;&|()'\"".contains($0) }).map { w -> String in
            String(w.split(separator: "/").last ?? w)
        })
        var out: Set<Need> = []
        if !words.isDisjoint(with: ["xcodebuild", "xcrun", "xcode-select", "xcbeautify", "xcpretty"]) { out.insert(.xcode) }
        if words.contains("swift") || words.contains("swiftc") { out.insert(.tool("swift")) }
        if !words.isDisjoint(with: ["cargo", "rustc", "rustup"]) { out.insert(.tool("cargo")) }
        if words.contains("dotnet") { out.insert(.tool("dotnet")) }
        if words.contains("go") { out.insert(.tool("go")) }
        if !words.isDisjoint(with: ["npm", "npx", "node", "pnpm", "yarn"]) { out.insert(.tool("node")) }
        if words.contains("docker") { out.insert(.tool("docker")) }
        if isGradle(words, lower) { out.insert(.tool("java")); out.insert(.tool("android")) }
        return out
    }

    static func isGradle(_ words: Set<String>, _ lower: String) -> Bool {
        !words.isDisjoint(with: ["gradle", "gradlew", "./gradlew", "gradlew.bat"]) || lower.contains("gradlew ")
    }

    /// Tools a host must be known to have: without them a job only fails after the copy.
    static let mustBeKnown: Set<String> = ["java", "android"]

    /// Why `host` can't run `command`, or nil when it can (or when its tools haven't been read yet).
    public static func cannotRunReason(_ command: String, host: BuildHost, health: BuildHostHealth) -> String? {
        let os = HostOS(host)
        for need in needs(command).sorted(by: { "\($0)" < "\($1)" }) {
            switch need {
            case .xcode:
                if os != .mac { return "Xcode tools need a Mac, and \(host.name) is a \(os.displayName)" }
                if health.reachable, health.xcodeVersion == nil { return "\(host.name) has no Xcode set up" }
            case .tool(let t):
                // A Mac always has `swift` when it has Xcode's command line tools; the probe says either way.
                if let tools = health.tools, health.reachable, tools[t] == nil, !(t == "swift" && health.xcodeVersion != nil) {
                    return t == "android" ? "\(host.name) has no Android SDK set up" : "\(t) isn't installed on \(host.name)"
                }
                if mustBeKnown.contains(t), health.tools?[t] == nil {
                    return t == "android" ? "\(host.name) has no Android SDK set up" : "\(t) isn't installed on \(host.name)"
                }
            }
        }
        return nil
    }

    /// How good a place for a build a computer is right now, worst first: one with room in memory before one
    /// without, one at full speed before one slowed by heat, then more cores, then more free memory, then
    /// more free disk. Free memory is in bytes: a percentage favors a small machine that sits idle.
    static func strength(_ h: BuildHostHealth) -> [UInt64] {
        let free = h.memoryTotalBytes.map { $0 / 100 * UInt64(max(0, h.memoryFreePercent ?? 0)) } ?? 0
        let tight = h.memoryTotalBytes != nil && h.memoryFreePercent != nil && free < 2 * 1_073_741_824
        // Memory in whole GB, so a passing few hundred MB doesn't decide it over disk space.
        return [tight ? 0 : 1, h.thermal == "throttled" ? 0 : 1, UInt64(max(0, h.cpuCount ?? 0)), free / 1_073_741_824,
                UInt64(max(0, h.memoryFreePercent ?? 0)) / 10, h.freeDiskBytes ?? 0]
    }

    private static func strongest(_ c: [(host: BuildHost, health: BuildHostHealth)]) -> (host: BuildHost, health: BuildHostHealth)? {
        c.max { strength($0.health).lexicographicallyPrecedes(strength($1.health)) }
    }

    /// The build computer to offer: enabled, reachable, healthy and idle, able to run `command`, the
    /// strongest of those (`strength`).
    public static func pick(_ candidates: [(host: BuildHost, health: BuildHostHealth)], command: String? = nil) -> (host: BuildHost, health: BuildHostHealth)? {
        strongest(candidates.filter { $0.host.enabled && $0.health.idle && fits($0, command) })
    }

    /// The build computer to run on when the caller didn't name one: idle first, else the strongest busy
    /// one (the job waits for its lock there, and moves if another frees up first).
    public static func choose(_ candidates: [(host: BuildHost, health: BuildHostHealth)], command: String? = nil) -> (host: BuildHost, health: BuildHostHealth)? {
        pick(candidates, command: command) ?? strongest(candidates.filter { $0.host.enabled && $0.health.healthy && fits($0, command) })
    }

    static func fits(_ c: (host: BuildHost, health: BuildHostHealth), _ command: String?) -> Bool {
        guard let command else { return true }
        return cannotRunReason(command, host: c.host, health: c.health) == nil
    }

    // MARK: Per-project routing

    /// What the gate does with a heavy command under a project's routing.
    public enum Verdict: Equatable, Sendable {
        /// Nothing to say about build computers.
        case none
        /// Today's behaviour: offer a free one when the build slot here is busy.
        case offerWhenBusy
        /// Hand the agent the `joiner remote run` line for this host now (`prefer`, `always`).
        case sendTo(host: String, waits: Bool)
    }

    /// `routing` is the project's choice (`BuildRouting.default` when it has none). `candidates` are the
    /// enabled hosts with their health. `command` can't be rewritten, only suggested.
    public static func verdict(routing: BuildRouting, command: String,
                               candidates: [(host: BuildHost, health: BuildHostHealth)]) -> Verdict {
        guard staysLocalReason(command) == nil else { return .none }
        let pool = candidates.filter { c in
            c.host.enabled && (routing.host.map { c.host.name.caseInsensitiveCompare($0) == .orderedSame } ?? true)
                && cannotRunReason(command, host: c.host, health: c.health) == nil
        }
        switch routing.mode {
        case .local: return .none
        case .offer: return .offerWhenBusy
        case .prefer:
            guard let h = pick(pool) else { return .none }
            return .sendTo(host: h.host.name, waits: false)
        case .always:
            guard let h = choose(pool) else { return .none }
            return .sendTo(host: h.host.name, waits: !h.health.idle)
        }
    }

    /// The gate's reply under `prefer` and `always`.
    public static func routedOffer(command: String, host: BuildHost, health: BuildHostHealth, always: Bool, waits: Bool) -> String {
        (always ? "This project builds on a build computer. " : "This project prefers a build computer, and \(host.name) is free. ")
            + (waits ? "\(host.name) is busy with another job, so it waits there for its turn. " : "")
            + "Run this command there instead (\(health.summary)):\n"
            + remoteCommand(for: command, host: host.name) + "\n"
            + "It copies the project's files to \(host.name), runs the command in the same folder, streams its output and exits with its exit code. "
            + "Add --pull <path> (before --) to copy results back. " + gradleNote(command) + warningsNote(health)
            + "To run it here anyway, run the same command again."
    }

    /// The remote command an agent can paste: its own command line, quoted as one argument.
    /// For a Gradle build: where its APK or AAB lands, to pull back.
    static func gradleNote(_ command: String) -> String {
        let lower = command.lowercased()
        let words = Set(lower.split(whereSeparator: { " \t\n;&|()'\"".contains($0) }).map(String.init))
        return isGradle(words, lower) ? "For a Gradle build, pull the module's outputs by their path from the project root, such as --pull app/build/outputs. " : ""
    }

    public static func remoteCommand(for command: String, host: String? = nil, cli: String = "\"$JOINER_CLI\"") -> String {
        cli + " remote run" + (host.map { " --host " + ShellQuote.quote($0) } ?? "") + " -- " + ShellQuote.quote(command)
    }

    /// The gate's offer for a shell command the hook held back. Nil when the command must stay here.
    public static func offer(command: String, host: BuildHost, health: BuildHostHealth, why: String) -> String? {
        guard staysLocalReason(command) == nil else { return nil }
        return "\(why) Build Mac \(host.name) is free (\(health.summary)). Instead of waiting, run this command there:\n"
            + remoteCommand(for: command, host: host.name) + "\n"
            + "It copies the project's files (git ls-files) to \(host.name), runs the command in the same folder, streams its output and exits with its exit code. "
            + "Add --pull <path> (before --) to copy results back, such as a built .app, an .xcresult or a log. " + gradleNote(command)
            + warningsNote(health)
            + "Archives, signing, uploads, simulator boots and device installs stay on this Mac. "
            + "To wait for the slot here instead, run the same command again."
    }

    /// A line for heavy_job_begin's queued reply, where the job is only a label.
    public static func queuedNote(host: BuildHost, health: BuildHostHealth) -> String {
        "Build Mac \(host.name) is free (\(health.summary)). If this job is a build or test that needs no signing, simulator or device, "
            + "you can run it there now instead of waiting (Gradle only goes to one with the Android SDK; device installs stay here): call heavy_job_end with the waitId to leave the line, then run "
            + "\"$JOINER_CLI\" remote run --host \(host.name) -- '<command>' (or the remote_run tool). " + warningsNote(health)
    }

    static func warningsNote(_ h: BuildHostHealth) -> String {
        h.warnings.isEmpty ? "" : "Note: " + h.warnings.joined(separator: "; ") + ". "
    }
}
