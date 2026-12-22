import Foundation

public enum MaestroTool {
    public static let installHint = #"Maestro is not installed. Install it with: curl -Ls "https://get.maestro.mobile.dev" | bash (needs Java 17+), then open a new shell or add ~/.maestro/bin to PATH. JoinerCode did not run it."#

    public static func isAvailable(runner: any CommandRunner) async -> Bool {
        guard let r = try? await runner.run(CommandSpec("maestro", ["--version"], timeout: 30)) else { return false }
        return r.exitCode == 0
    }

    /// Argument list for `maestro ... test`. Flag spelling follows Maestro 1.x docs and was not checked against a live install.
    public static func testArguments(file: String, platform: DevicePlatform, device: String?, junitPath: String, debugDir: String,
                                     env: [String] = []) -> [String] {
        var a = ["--platform", platform.rawValue]
        if let device, !device.isEmpty { a += ["--device", device] }
        a += ["test"] + env.flatMap { ["-e", $0] } + [file, "--format", "junit", "--output", junitPath, "--debug-output", debugDir]
        return a
    }
}

// MARK: Flow files

public struct FlowInfo: Sendable, Equatable {
    public var path: String
    public var relativePath: String
    public var appID: String?
    public var name: String?
    public var commandCount: Int
}

public enum MaestroFlows {
    public static func list(directory: String) -> [FlowInfo] {
        let fm = FileManager.default
        guard let e = fm.enumerator(atPath: directory) else { return [] }
        var out: [FlowInfo] = []
        for case let rel as String in e {
            if e.level > 4 { e.skipDescendants(); continue }
            let lower = rel.lowercased()
            guard lower.hasSuffix(".yaml") || lower.hasSuffix(".yml") else { continue }
            if (rel as NSString).lastPathComponent.lowercased().hasPrefix("config.") { continue }
            let path = directory + "/" + rel
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            out.append(summarize(text: text, path: path, relativePath: rel))
        }
        return out.sorted { $0.relativePath < $1.relativePath }
    }

    public static func summarize(text: String, path: String, relativePath: String) -> FlowInfo {
        var appID: String?, name: String?
        var commands = 0
        var pastHeader = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "---" { pastHeader = true; continue }
            if !pastHeader, t.hasPrefix("appId:") { appID = value(t, "appId:") }
            if !pastHeader, t.hasPrefix("name:") { name = value(t, "name:") }
            if line.hasPrefix("- ") || line.hasPrefix("-\n") { commands += 1 }
        }
        return FlowInfo(path: path, relativePath: relativePath, appID: appID, name: name, commandCount: commands)
    }

    private static func value(_ line: String, _ key: String) -> String {
        line.dropFirst(key.count).trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    /// Line-level checks. There is no YAML parser in the app, so this only catches mistakes that make Maestro fail at once.
    public static func validate(_ yaml: String) -> [String] {
        var problems: [String] = []
        let lines = yaml.components(separatedBy: "\n")
        if yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ["The flow is empty."] }
        if lines.contains(where: { $0.hasPrefix("\t") || $0.contains("\t- ") }) { problems.append("Tabs are not allowed in YAML indentation; use spaces.") }
        let hasAppID = lines.contains { $0.hasPrefix("appId:") && $0.dropFirst(6).trimmingCharacters(in: .whitespaces).count > 0 }
        if !hasAppID { problems.append("Missing a header line like `appId: com.example.app` at the top.") }
        if !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            problems.append("Missing the `---` line that separates the header from the commands.")
        }
        let afterSep = yaml.components(separatedBy: "\n---").dropFirst().joined(separator: "\n")
        if !afterSep.split(separator: "\n").contains(where: { $0.hasPrefix("- ") }) {
            problems.append("No commands found after `---`. Commands are list items such as `- launchApp` or `- tapOn: \"Sign in\"`.")
        }
        for (i, l) in lines.enumerated() {
            if let q = scalarStartQuote(l), !closesQuote(l, q) {
                problems.append("Line \(i + 1): unterminated \(q) quote.")
            }
        }
        return problems
    }

    private static func scalarStartQuote(_ line: String) -> Character? {
        let t = line.trimmingCharacters(in: .whitespaces)
        var rest = Substring(t)
        if rest.hasPrefix("- ") { rest = rest.dropFirst(2).drop(while: { $0 == " " }) }
        if let colon = rest.firstIndex(of: ":"), !rest.hasPrefix("\""), !rest.hasPrefix("'") {
            rest = rest[rest.index(after: colon)...].drop(while: { $0 == " " })
        }
        guard let f = rest.first, f == "\"" || f == "'" else { return nil }
        return f
    }

    private static func closesQuote(_ line: String, _ q: Character) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let start = t.firstIndex(of: q) else { return true }
        var escaped = false
        var count = 0
        for ch in t[start...] {
            if escaped { escaped = false; continue }
            if ch == "\\" && q == "\"" { escaped = true; continue }
            if ch == q { count += 1 }
        }
        return count % 2 == 0
    }

    public static func safeName(_ name: String) -> String? {
        let base = name.hasSuffix(".yaml") ? String(name.dropLast(5)) : name
        guard !base.isEmpty, base.count <= 80, base.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else { return nil }
        return base
    }
}

// MARK: Result parsing

public struct MaestroStep: Sendable, Equatable {
    public enum Status: String, Sendable { case passed, failed, warned, skipped }
    public var name: String
    public var status: Status
}

public struct MaestroFlowResult: Sendable, Equatable {
    public var name: String
    public var passed: Bool
    public var durationSeconds: Double?
    public var failureMessage: String?
}

public struct MaestroReport: Sendable, Equatable {
    public var flows: [MaestroFlowResult]
    public var steps: [MaestroStep]
    public var failingStep: String?
    public var screenshot: String?
    public var passed: Bool
}

public enum MaestroParser {
    /// `<testsuite><testcase name=".." time=".."><failure message="..">text</failure></testcase></testsuite>`
    public static func parseJUnit(_ xml: String) -> [MaestroFlowResult] {
        let d = JUnitDelegate()
        let p = XMLParser(data: Data(xml.utf8))
        p.delegate = d
        _ = p.parse()
        return d.results
    }

    private final class JUnitDelegate: NSObject, XMLParserDelegate {
        var results: [MaestroFlowResult] = []
        var current: MaestroFlowResult?
        var failureText = ""
        var inFailure = false
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            switch name {
            case "testcase":
                current = MaestroFlowResult(name: a["name"] ?? a["classname"] ?? "flow", passed: true,
                                            durationSeconds: a["time"].flatMap(Double.init), failureMessage: nil)
                // Maestro also marks results with a status attribute.
                if let s = a["status"], s.uppercased() == "ERROR" || s.uppercased() == "FAILED" { current?.passed = false }
            case "failure", "error":
                inFailure = true; failureText = ""
                current?.passed = false
                if let m = a["message"], !m.isEmpty { current?.failureMessage = m }
            default: break
            }
        }
        func parser(_ parser: XMLParser, foundCharacters s: String) { if inFailure { failureText += s } }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "failure", "error":
                inFailure = false
                let t = failureText.trimmingCharacters(in: .whitespacesAndNewlines)
                if current?.failureMessage == nil, !t.isEmpty { current?.failureMessage = String(t.prefix(400)) }
            case "testcase":
                if let c = current { results.append(c) }
                current = nil
            default: break
            }
        }
    }

    static func stripANSI(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }

    /// Best-effort parse of the console log. Handles lines such as ` ║  ✅   Tap on "Login"` and `Tap on "Login"... COMPLETED`.
    public static func parseConsole(_ text: String) -> [MaestroStep] {
        var steps: [MaestroStep] = []
        for raw in stripANSI(text).split(whereSeparator: \.isNewline) {
            var line = String(raw)
            line = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t║│|"))
            if line.isEmpty || line.hasPrefix("[Passed]") || line.hasPrefix("[Failed]") || line.hasPrefix("Running on") { continue }
            var status: MaestroStep.Status?
            let markers: [(String, MaestroStep.Status)] = [("✅", .passed), ("❌", .failed), ("⚠️", .warned), ("⏭️", .skipped)]
            for (m, s) in markers where line.contains(m) {
                status = s
                line = line.replacingOccurrences(of: m, with: "")
            }
            if status == nil {
                let words: [(String, MaestroStep.Status)] = [("COMPLETED", .passed), ("FAILED", .failed), ("WARNED", .warned), ("SKIPPED", .skipped)]
                for (w, s) in words where line.hasSuffix(w) {
                    status = s
                    line = String(line.dropLast(w.count))
                }
            }
            guard let status else { continue }
            let name = line.trimmingCharacters(in: CharacterSet(charactersIn: " .\t"))
            if !name.isEmpty { steps.append(MaestroStep(name: name, status: status)) }
        }
        return steps
    }

    /// Combines JUnit (authoritative for pass or fail) with console steps (for the failing step).
    public static func report(junit: String?, console: String, screenshot: String?, exitCode: Int32) -> MaestroReport {
        let flows = junit.map(parseJUnit) ?? []
        let steps = parseConsole(console)
        let failedStep = steps.first { $0.status == .failed }?.name
        let junitFailed = flows.contains { !$0.passed }
        let passed = flows.isEmpty ? exitCode == 0 : !junitFailed
        let failing = passed ? nil : (failedStep ?? flows.first { !$0.passed }?.failureMessage)
        return MaestroReport(flows: flows, steps: steps, failingStep: failing, screenshot: passed ? nil : screenshot, passed: passed)
    }

    /// Newest PNG under the debug output folder, preferring Maestro's failure screenshots.
    public static func failureScreenshot(in dir: String) -> String? {
        guard let e = FileManager.default.enumerator(atPath: dir) else { return nil }
        var best: (path: String, date: Date, failed: Bool)?
        for case let rel as String in e where rel.lowercased().hasSuffix(".png") {
            let path = dir + "/" + rel
            let date = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
            let failed = rel.contains("❌") || rel.lowercased().contains("fail")
            if let b = best {
                if (failed && !b.failed) || (failed == b.failed && date > b.date) { best = (path, date, failed) }
            } else { best = (path, date, failed) }
        }
        return best?.path
    }

    public static func format(_ r: MaestroReport, flowFile: String, maxSteps: Int = 40) -> String {
        var lines = [r.passed ? "PASSED \(flowFile)" : "FAILED \(flowFile)"]
        for f in r.flows { lines.append("flow \(f.name): \(f.passed ? "passed" : "failed")" + (f.durationSeconds.map { String(format: " (%.1f s)", $0) } ?? "")) }
        if !r.steps.isEmpty {
            let shown = r.steps.count > maxSteps ? Array(r.steps.suffix(maxSteps)) : r.steps
            if r.steps.count > maxSteps { lines.append("(\(r.steps.count - maxSteps) earlier steps omitted)") }
            for s in shown { lines.append("  \(s.status.rawValue) \(s.name)") }
        }
        if let f = r.failingStep { lines.append("Failing step: \(f)") }
        if let m = r.flows.first(where: { !$0.passed })?.failureMessage, m != r.failingStep { lines.append("Reason: \(m)") }
        if let s = r.screenshot { lines.append("Failure screenshot: \(s)") }
        return lines.joined(separator: "\n")
    }
}
