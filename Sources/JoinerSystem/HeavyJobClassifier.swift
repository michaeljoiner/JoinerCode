import Foundation
import JoinerProtocol

/// Classifies a shell command line (as seen by an agent's PreToolUse hook) into a heavy job kind.
/// It looks at the command position of every pipeline/list segment, so `echo xcodebuild` and
/// `grep gradle build.gradle` are not heavy, while `cd app && ./gradlew assembleDebug` is.
public enum HeavyJobClassifier {
    /// `ignoringDeviceBoots` leaves out simulator and emulator boots (the hook takes a device lease for
    /// those instead of a heavy-job slot), so only the rest of the command line is classified.
    public static func classify(_ command: String, ignoringDeviceBoots: Bool) -> HeavyJobKind? {
        classify(command, depth: 0, skipBoots: ignoringDeviceBoots)
    }

    /// Kept as its own overload so `HeavyJobClassifier.classify` still passes as a `(String) -> HeavyJobKind?`.
    public static func classify(_ command: String) -> HeavyJobKind? {
        classify(command, depth: 0, skipBoots: false)
    }

    private static func classify(_ command: String, depth: Int, skipBoots: Bool) -> HeavyJobKind? {
        guard depth < 4 else { return nil }
        let text = stripHeredocs(command)
        for segment in segments(of: text) {
            let words = stripPrefixes(segment)
            if skipBoots, deviceBoot(words: words, depth: depth) != nil { continue }
            if let kind = classify(words: words, depth: depth, skipBoots: skipBoots) { return kind }
        }
        for sub in quotedSubstitutions(text) {
            if let kind = classify(sub, depth: depth + 1, skipBoots: skipBoots) { return kind }
        }
        return nil
    }

    // MARK: Labels

    /// Device work bundled into the same shell command as a heavy build: screen captures or recordings, UI
    /// dumps, or a wait of 20 s or more. The whole command holds the build slot, so a build followed by a
    /// capture loop keeps others waiting long after the build is done. Returns a short name for the first
    /// such step ("adb screencap", "sleep 60"), nil when there is none or nothing heavy.
    public static func bundledDeviceWork(_ command: String) -> String? {
        let segs = segments(of: command).map(stripPrefixes).filter { !$0.isEmpty }
        guard segs.contains(where: { classify(words: $0, depth: 0) != nil }) else { return nil }
        for w in segs where classify(words: w, depth: 0) == nil {
            let tool = basename(w[0])
            if tool == "sleep", w.count > 1, let n = Double(w[1].trimmingCharacters(in: CharacterSet(charactersIn: "s"))), n >= 20 {
                return "sleep \(w[1])"
            }
            if tool == "adb", let step = w.first(where: { ["screencap", "screenrecord", "uiautomator"].contains($0) }) {
                return "adb \(step)"
            }
            if (tool == "xcrun" && w.dropFirst().first == "simctl") || tool == "simctl",
               let step = w.first(where: { ["screenshot", "recordVideo"].contains($0) }) {
                return "simctl io \(step)"
            }
        }
        return nil
    }

    /// What to show for a gated command: the segment that made it heavy, with `VAR=...` prefixes, `cd`
    /// steps and wrappers such as `scripts/heavy.sh` dropped and long paths cut to their last part. A
    /// hook line like `S=/private/tmp/.../scratchpad; df -h /; ./gradlew -q :app:assembleDebug > $S/b.log`
    /// shows as `./gradlew -q :app:assembleDebug`. Text that holds no heavy command (a heavy_job_begin
    /// label) comes back as given, cut to `limit`.
    public static func label(_ command: String, limit: Int = 60) -> String {
        let text = stripHeredocs(command)
        let wrappers: Set<String> = ["heavy.sh", "with-build-lock.sh"]
        for segment in segments(of: text) {
            var words = stripPrefixes(segment)
            // A wrapper announces its own job, so the classifier doesn't call it heavy; what it runs is the label.
            let wrapped = words.first.map { wrappers.contains(basename($0)) } ?? false
            guard wrapped || classify(words: words, depth: 0) != nil else { continue }
            while let first = words.first, wrappers.contains(basename(first)) { words.removeFirst() }
            let shown = words.prefix { !$0.hasPrefix(">") && !$0.hasPrefix("2>") && $0 != "|" }.map(shortPath)
            let line = shown.joined(separator: " ")
            if !line.isEmpty { return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line }
        }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? String(trimmed.prefix(limit - 1)) + "…" : trimmed
    }

    /// `/Users/me/Websites/app/scripts/build.sh` -> `build.sh`; short or relative words are kept.
    static func shortPath(_ w: String) -> String {
        guard w.count > 24, w.hasPrefix("/") || w.hasPrefix("~") else { return w }
        return basename(w)
    }

    // MARK: Device boots

    /// A simulator or emulator boot found in a command line. `id` is what the lease is keyed by: the
    /// simulator's udid or name as typed, or `avd:<name>` for an emulator (the key emu_boot uses).
    public struct DeviceBoot: Sendable, Equatable {
        public var platform: DevicePlatform
        public var id: String
        public var name: String
    }

    public static func deviceBoot(_ command: String) -> DeviceBoot? {
        deviceBoot(command, depth: 0)
    }

    private static func deviceBoot(_ command: String, depth: Int) -> DeviceBoot? {
        guard depth < 4 else { return nil }
        let text = stripHeredocs(command)
        for segment in segments(of: text) {
            if let b = deviceBoot(words: stripPrefixes(segment), depth: depth) { return b }
        }
        for sub in quotedSubstitutions(text) {
            if let b = deviceBoot(sub, depth: depth + 1) { return b }
        }
        return nil
    }

    private static func deviceBoot(words: [String], depth: Int) -> DeviceBoot? {
        guard let head = words.first else { return nil }
        let args = Array(words.dropFirst())
        switch basename(head) {
        case "xcrun":
            let rest = xcrunTool(args)
            guard let tool = rest.first else { return nil }
            if basename(tool) == "simctl" { return simctlBoot(Array(rest.dropFirst())) }
            return deviceBoot(words: stripPrefixes(Array(rest)), depth: depth)
        case "simctl":
            return simctlBoot(args)
        case "emulator":
            if args.contains(where: { ["-list-avds", "-version", "-help", "-list-cameras", "-help-all"].contains($0) }) { return nil }
            var avd: String?
            for (i, a) in args.enumerated() {
                if a == "-avd", i + 1 < args.count { avd = args[i + 1]; break }
                if a.hasPrefix("@"), a.count > 1 { avd = String(a.dropFirst()); break }
            }
            return avd.map { DeviceBoot(platform: .android, id: "avd:" + $0, name: $0) }
        case "bash", "sh", "zsh", "dash":
            if let idx = args.firstIndex(where: isCommandFlag), idx + 1 < args.count { return deviceBoot(args[idx + 1], depth: depth + 1) }
            return nil
        default:
            return nil
        }
    }

    private static func simctlBoot(_ args: [String]) -> DeviceBoot? {
        let words = args.filter { !$0.hasPrefix("-") }
        guard words.first == "boot", words.count >= 2 else { return nil }
        return DeviceBoot(platform: .ios, id: words[1], name: words[1])
    }

    /// `xcrun [options] tool args...`: the words from the tool on.
    private static func xcrunTool(_ args: [String]) -> ArraySlice<String> {
        var rest = args[...]
        while let f = rest.first, f.hasPrefix("-") {
            rest = rest.dropFirst()
            if ["--sdk", "-sdk", "--toolchain", "-toolchain"].contains(f) { rest = rest.dropFirst() }
        }
        return rest
    }

    /// `-c` alone or in a flag cluster (`-lc`, `-ic`, `-ec`): the next word is the command string.
    static func isCommandFlag(_ a: String) -> Bool {
        a.hasPrefix("-") && !a.hasPrefix("--") && a.count >= 2 && a.dropFirst().allSatisfy(\.isLetter) && a.contains("c")
    }

    // MARK: Substitutions in double quotes

    /// The commands inside `$(...)` and backticks within double quotes (`echo "$(xcodebuild build)"` runs
    /// xcodebuild). Single-quoted text runs nothing and is skipped.
    static func quotedSubstitutions(_ command: String) -> [String] {
        guard command.contains("\"") else { return [] }
        let chars = Array(command)
        var out: [String] = []
        var i = 0
        var inDouble = false
        while i < chars.count {
            let ch = chars[i]
            if !inDouble {
                if ch == "\\" { i += 2; continue }
                if ch == "'" {
                    i += 1
                    while i < chars.count, chars[i] != "'" { i += 1 }
                    i += 1; continue
                }
                if ch == "\"" { inDouble = true }
                i += 1; continue
            }
            if ch == "\\" { i += 2; continue }
            if ch == "\"" { inDouble = false; i += 1; continue }
            if ch == "`" {
                var j = i + 1
                while j < chars.count, chars[j] != "`" { j += 1 }
                out.append(String(chars[(i + 1)..<min(j, chars.count)]))
                i = j + 1; continue
            }
            if ch == "$", i + 1 < chars.count, chars[i + 1] == "(" {
                var depth = 1, j = i + 2
                while j < chars.count {
                    if chars[j] == "(" { depth += 1 } else if chars[j] == ")" { depth -= 1; if depth == 0 { break } }
                    j += 1
                }
                out.append(String(chars[(i + 2)..<min(j, chars.count)]))
                i = j + 1; continue
            }
            i += 1
        }
        return out.filter { !$0.allSatisfy(\.isWhitespace) }
    }

    // MARK: Heredocs

    /// Drops heredoc bodies (and their terminator lines): `cat > notes.md <<'EOF'` followed by lines
    /// that mention xcodebuild writes a file, it runs nothing.
    static func stripHeredocs(_ command: String) -> String {
        guard command.contains("<<") else { return command }
        var out: [Substring] = []
        var pending: [(tag: String, dash: Bool)] = []
        for line in command.split(separator: "\n", omittingEmptySubsequences: false) {
            if let p = pending.first {
                let body = p.dash ? line.drop(while: { $0 == "\t" }) : line[...]
                if body == p.tag { pending.removeFirst() }
                continue
            }
            out.append(line)
            pending += heredocTags(in: line)
        }
        return out.joined(separator: "\n")
    }

    /// The heredoc terminators a line opens (`<<EOF`, `<<-'EOF'`, `<< "END"`); here-strings (`<<<`) open none.
    static func heredocTags(in line: Substring) -> [(tag: String, dash: Bool)] {
        var tags: [(String, Bool)] = []
        var quote: Character?
        var i = line.startIndex
        while i < line.endIndex {
            let ch = line[i]
            let next = line.index(after: i)
            if let q = quote { if ch == q { quote = nil }; i = next; continue }
            if ch == "'" || ch == "\"" { quote = ch; i = next; continue }
            if ch == "\\" { i = next < line.endIndex ? line.index(after: next) : next; continue }
            guard ch == "<", next < line.endIndex, line[next] == "<" else { i = next; continue }
            var j = line.index(after: next)
            if j < line.endIndex, line[j] == "<" {
                while j < line.endIndex, line[j] == "<" { j = line.index(after: j) }
                i = j; continue
            }
            var dash = false
            if j < line.endIndex, line[j] == "-" { dash = true; j = line.index(after: j) }
            while j < line.endIndex, line[j] == " " || line[j] == "\t" { j = line.index(after: j) }
            var tag = ""
            if j < line.endIndex, line[j] == "'" || line[j] == "\"" {
                let q = line[j]
                j = line.index(after: j)
                while j < line.endIndex, line[j] != q { tag.append(line[j]); j = line.index(after: j) }
                if j < line.endIndex { j = line.index(after: j) }
            } else {
                while j < line.endIndex, !" \t;&|<>()".contains(line[j]) {
                    if line[j] != "\\" { tag.append(line[j]) }
                    j = line.index(after: j)
                }
            }
            if !tag.isEmpty { tags.append((tag, dash)) }
            i = j
        }
        return tags
    }

    // MARK: Tokenising

    /// Splits on `; & && || | newline ( )` and command substitution markers, honouring quotes.
    /// Returns each segment as a list of unquoted words.
    static func segments(of command: String) -> [[String]] {
        var segments: [[String]] = []
        var words: [String] = []
        var current = ""
        var hasWord = false
        var quote: Character?
        var escaped = false

        func endWord() { if hasWord { words.append(current) }; current = ""; hasWord = false }
        func endSegment() { endWord(); if !words.isEmpty { segments.append(words) }; words = [] }

        for ch in command {
            if escaped { current.append(ch); hasWord = true; escaped = false; continue }
            if let q = quote {
                if ch == q { quote = nil }
                else if ch == "\\" && q == "\"" { escaped = true }
                else { current.append(ch) }
                continue
            }
            switch ch {
            case "\\": escaped = true; hasWord = true
            case "'", "\"": quote = ch; hasWord = true
            case " ", "\t": endWord()
            case ";", "&", "|", "\n", "(", ")", "`": endSegment()
            default: current.append(ch); hasWord = true
            }
        }
        endSegment()
        return segments
    }

    private static let keywords: Set<String> = ["then", "do", "else", "elif", "if", "while", "until", "!", "time", "builtin", "{", "}"]
    private static let simpleWrappers: Set<String> = ["sudo", "nohup", "nice", "caffeinate", "command", "exec", "arch", "stdbuf", "ionice", "setsid", "env", "timeout", "gtimeout", "time"]

    /// Removes leading `VAR=1` assignments, shell keywords and transparent wrappers.
    private static func stripPrefixes(_ input: [String]) -> [String] {
        var w = input[...]
        var changed = true
        while changed, let first = w.first {
            changed = false
            if isAssignment(first) || keywords.contains(first) {
                w = w.dropFirst(); changed = true
            } else if simpleWrappers.contains(basename(first)) {
                let wrapper = basename(first)
                w = w.dropFirst(); changed = true
                // Skip the wrapper's own options, assignments and (for timeout/nice) numeric args.
                while let next = w.first {
                    if next.hasPrefix("-") || isAssignment(next) || (["timeout", "gtimeout", "nice"].contains(wrapper) && next.first?.isNumber == true) {
                        // `arch -arm64`, `nice -n 10`, `env -i`: consume a following number for -n/-u style flags
                        w = w.dropFirst()
                        if wrapper == "nice", next == "-n", w.first?.first?.isNumber == true { w = w.dropFirst() }
                    } else { break }
                }
            }
        }
        return Array(w)
    }

    private static func isAssignment(_ word: String) -> Bool {
        guard let eq = word.firstIndex(of: "="), eq != word.startIndex else { return false }
        return word[..<eq].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    // MARK: Classification

    /// Value-taking options of `swift`, skipped to find the subcommand (`swift --package-path X build`).
    private static let swiftValueFlags: Set<String> = [
        "--package-path", "-C", "--chdir", "--scratch-path", "--build-path", "--cache-path", "--config-path",
        "--security-path", "--swift-sdks-path", "-c", "--configuration", "--sdk", "--triple", "--jobs", "-j",
        "--toolchain", "-Xswiftc", "-Xcc", "-Xlinker", "-Xcxx", "--swift-sdk", "--arch",
    ]

    /// `npm run <script>` / `yarn <script>`: build and render scripts are heavy.
    private static func scriptKind(_ script: String) -> HeavyJobKind? {
        if script == "build" || script.hasPrefix("build:") { return .other }
        if script == "render" || script.hasPrefix("render:") { return .ffmpeg }
        return nil
    }

    private static func classify(words: [String], depth: Int, skipBoots: Bool = false) -> HeavyJobKind? {
        guard let head = words.first else { return nil }
        let name = basename(head)
        let args = Array(words.dropFirst())
        let nonFlags = args.filter { !$0.hasPrefix("-") }

        switch name {
        case "bundle":
            // bundle exec fastlane beta
            guard let i = args.firstIndex(of: "exec"), args[..<i].allSatisfy({ $0.hasPrefix("-") }) else { return nil }
            return classify(words: stripPrefixes(Array(args[(i + 1)...])), depth: depth, skipBoots: skipBoots)

        case "watch":
            var rest = args[...]
            while let f = rest.first, f.hasPrefix("-") {
                rest = rest.dropFirst()
                if ["-n", "--interval"].contains(f) { rest = rest.dropFirst() }
            }
            return classify(words: stripPrefixes(Array(rest)), depth: depth, skipBoots: skipBoots)

        case "parallel":
            // parallel [options] command ::: args
            var rest = args[...]
            let valued: Set<String> = ["-j", "-P", "--jobs", "-S", "--sshlogin", "-a", "--arg-file", "--joblog", "--delay", "--timeout"]
            while let f = rest.first, f.hasPrefix("-") {
                rest = rest.dropFirst()
                if valued.contains(f) { rest = rest.dropFirst() }
            }
            let cmd = rest.prefix { $0 != ":::" && $0 != "::::" }
            return classify(words: stripPrefixes(Array(cmd)), depth: depth, skipBoots: skipBoots)

        case "script":
            // script [-aqkr] [-t time] [file [command ...]]
            var rest = args[...]
            while let f = rest.first, f.hasPrefix("-") {
                rest = rest.dropFirst()
                if f == "-t" { rest = rest.dropFirst() }
            }
            return classify(words: stripPrefixes(Array(rest.dropFirst())), depth: depth, skipBoots: skipBoots)

        case "xargs":
            var rest = args[...]
            let valued: Set<String> = ["-n", "-P", "-I", "-L", "-s", "-E", "-d", "-J", "-R"]
            while let f = rest.first, f.hasPrefix("-") {
                rest = rest.dropFirst()
                if valued.contains(f) { rest = rest.dropFirst() }
            }
            return classify(words: stripPrefixes(Array(rest)), depth: depth, skipBoots: skipBoots)

        case "find":
            for (i, a) in args.enumerated() where ["-exec", "-execdir", "-ok", "-okdir"].contains(a) {
                let cmd = args[(i + 1)...].prefix { $0 != ";" && $0 != "+" }
                if let k = classify(words: stripPrefixes(Array(cmd)), depth: depth, skipBoots: skipBoots) { return k }
            }
            return nil

        case "make", "gmake":
            if args.contains(where: { ["-n", "--dry-run", "-q", "--question", "--version", "-v", "--help", "-h"].contains($0) }) { return nil }
            if !nonFlags.isEmpty, nonFlags.allSatisfy({ ["clean", "help", "distclean"].contains($0) }) { return nil }
            return .other

        case "cargo":
            guard let sub = nonFlags.first(where: { !$0.hasPrefix("+") }) else { return nil }
            return ["build", "b", "test", "t", "run", "r", "bench", "install", "check", "c", "clippy", "doc"].contains(sub) ? .other : nil

        case "cmake":
            return args.contains("--build") ? .other : nil

        case "ninja":
            if args.contains(where: { ["-t", "--version", "-n", "-h", "--help"].contains($0) }) { return nil }
            return .other

        case "docker", "podman":
            guard let sub = nonFlags.first else { return nil }
            if sub == "build" { return .other }
            if sub == "buildx", nonFlags.dropFirst().contains(where: { $0 == "build" || $0 == "bake" }) { return .other }
            if sub == "compose", nonFlags.contains("build") || (nonFlags.contains("up") && args.contains("--build")) { return .other }
            return nil

        case "xcodebuild":
            let light: Set<String> = ["-version", "-showsdks", "-list", "-help", "-usage", "-showBuildSettings", "-showdestinations", "-checkFirstLaunchStatus", "-runFirstLaunch", "-license"]
            if args.contains(where: light.contains) { return nil }
            return args.contains("archive") || args.contains("-exportArchive") ? .archive : .xcodebuild

        case "swift":
            var rest = args[...]
            while let f = rest.first, f.hasPrefix("-") {
                rest = rest.dropFirst()
                if swiftValueFlags.contains(f) { rest = rest.dropFirst() }
            }
            guard let sub = rest.first else { return nil }
            return ["build", "test", "run"].contains(sub) ? .swiftBuild : nil
        case "swift-build", "swift-test", "swiftc", "swift-frontend":
            return args.contains("--version") ? nil : .swiftBuild

        case "gradle", "gradlew", "gradlew.bat":
            let light: Set<String> = ["--version", "-v", "--help", "-h", "--stop", "--status"]
            if args.contains(where: light.contains) { return nil }
            return .gradle

        case "ffmpeg":
            if args.contains(where: { ["-version", "-h", "-help", "-buildconf", "-formats", "-codecs", "-encoders", "-decoders"].contains($0) }) { return nil }
            return .ffmpeg

        case "xcrun":
            // xcrun [options] tool args...
            let rest = xcrunTool(args)
            guard let tool = rest.first else { return nil }
            if basename(tool) == "simctl" {
                let sub = rest.dropFirst().filter { !$0.hasPrefix("-") }.first
                return sub == "boot" ? .other : nil
            }
            return classify(words: Array(stripPrefixes(Array(rest))), depth: depth, skipBoots: skipBoots)

        case "simctl":
            return nonFlags.first == "boot" ? .other : nil

        case "emulator", "qemu-system-aarch64", "qemu-system-x86_64":
            if args.contains(where: { ["-list-avds", "-version", "-help", "-list-cameras", "-help-all"].contains($0) }) { return nil }
            return .other

        case "remotion":
            return ["render", "still", "lambda"].contains(nonFlags.first ?? "") ? .ffmpeg : nil

        case "fastlane":
            guard let lane = nonFlags.first else { return nil }
            if ["android"].contains(lane) { return .gradle }
            if ["init", "help", "lanes", "env", "list", "actions", "action", "new_action"].contains(lane) { return nil }
            return .archive

        case "npx", "bunx", "pnpx", "pnpm", "yarn", "npm", "bun":
            // npx remotion render, pnpm dlx remotion render, npm exec -- remotion render
            var rest = args[...]
            while let f = rest.first, f.hasPrefix("-") || ["dlx", "exec", "x"].contains(f) { rest = rest.dropFirst() }
            guard let tool = rest.first else { return nil }
            if tool == "run" || tool == "run-script" {
                return rest.dropFirst().first(where: { !$0.hasPrefix("-") }).flatMap(scriptKind)
            }
            // yarn, pnpm and bun run package scripts by name.
            if ["yarn", "pnpm", "bun"].contains(name), let k = scriptKind(tool) { return k }
            if ["install", "i", "add", "test", "start", "ci"].contains(tool) { return nil }
            return classify(words: stripPrefixes(Array(rest)), depth: depth, skipBoots: skipBoots)

        case "whisper", "whisper-cli", "whisper-cpp", "mlx_whisper", "llama-cli", "llama-bench", "mlx_lm.generate", "mlx_lm.lora":
            return .mlInference

        case "python", "python3", "uv":
            if let idx = args.firstIndex(of: "-m"), idx + 1 < args.count,
               ["mlx_lm", "mlx_whisper", "mlx_vlm", "whisper", "transformers"].contains(args[idx + 1]) { return .mlInference }
            return nil

        case "bash", "sh", "zsh", "dash":
            if let idx = args.firstIndex(where: isCommandFlag), idx + 1 < args.count {
                return classify(args[idx + 1], depth: depth + 1, skipBoots: skipBoots)
            }
            if let script = nonFlags.first, basename(script).hasPrefix("gradlew") { return .gradle }
            return nil

        default:
            return nil
        }
    }
}
