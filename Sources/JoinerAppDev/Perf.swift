import Foundation

public enum PerfTemplate: String, Sendable, CaseIterable {
    case time, alloc, launch

    public var instrumentsName: String {
        switch self { case .time: "Time Profiler"; case .alloc: "Allocations"; case .launch: "App Launch" }
    }
}

/// Where trace files live, and the age-based cleanup. Traces are large, so they never go back to the agent.
public enum TraceStore {
    public static let retention: TimeInterval = 3 * 24 * 3600

    public static func defaultDirectory(home: String = NSHomeDirectory()) -> String {
        home + "/Library/Application Support/JoinerCode/traces"
    }

    public static func newPath(directory: String, label: String, template: PerfTemplate, ext: String, now: Date = .now) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let safe = GoldenDevice.sanitize(label)
        return "\(directory)/\(safe)-\(template.rawValue)-\(f.string(from: now)).\(ext)"
    }

    /// Creates the folder and deletes entries last modified more than `maxAge` seconds ago. Returns the removed names.
    @discardableResult
    public static func cleanup(directory: String, maxAge: TimeInterval = retention, now: Date = .now) -> [String] {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var removed: [String] = []
        for name in (try? fm.contentsOfDirectory(atPath: directory)) ?? [] {
            let p = directory + "/" + name
            guard let date = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date else { continue }
            if now.timeIntervalSince(date) > maxAge, (try? fm.removeItem(atPath: p)) != nil { removed.append(name) }
        }
        return removed.sorted()
    }

    public static func sizeOnDisk(_ path: String) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return ((try? fm.attributesOfItem(atPath: path))?[.size] as? Int64) ?? 0 }
        var total: Int64 = 0
        if let e = fm.enumerator(atPath: path) {
            for case let rel as String in e { total += ((try? fm.attributesOfItem(atPath: path + "/" + rel))?[.size] as? Int64) ?? 0 }
        }
        return total
    }
}

public enum Perf {
    // MARK: iOS (xctrace)

    public static func xctraceRecord(template: PerfTemplate, udid: String, seconds: Int, output: String,
                                     attach process: String?, launchPath: String?) -> CommandSpec {
        var args = ["xctrace", "record", "--template", template.instrumentsName, "--device", udid,
                    "--time-limit", "\(max(1, seconds))s", "--output", output, "--no-prompt"]
        if let launchPath, template == .launch { args += ["--launch", "--", launchPath] }
        else if let process { args += ["--attach", process] }
        return CommandSpec("xcrun", args, timeout: Double(seconds) + 240)
    }

    public static func xctraceTOC(trace: String) -> CommandSpec {
        CommandSpec("xcrun", ["xctrace", "export", "--input", trace, "--toc"], timeout: 120)
    }

    public struct TraceSummary: Sendable, Equatable {
        public var template: String?
        public var durationSeconds: Double?
        public var processes: [String]
        public var tables: [String]
        public var device: String?
    }

    /// Reads the table of contents XML from `xctrace export --toc`. Element names follow Apple's output as I know it; the parser ignores what it does not recognize.
    public static func parseTOC(_ xml: String) -> TraceSummary {
        let d = TOCDelegate()
        let p = XMLParser(data: Data(xml.utf8))
        p.delegate = d
        _ = p.parse()
        return TraceSummary(template: d.template, durationSeconds: d.duration, processes: d.processes, tables: d.tables, device: d.device)
    }

    private final class TOCDelegate: NSObject, XMLParserDelegate {
        var template: String?, duration: Double?, device: String?
        var processes: [String] = [], tables: [String] = []
        var text = ""
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            text = ""
            switch name {
            case "process": if let n = a["name"], !processes.contains(n) { processes.append(n) }
            case "table": if let s = a["schema"], !tables.contains(s) { tables.append(s) }
            case "device": device = a["name"] ?? device
            default: break
            }
        }
        func parser(_ parser: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "duration", duration == nil { duration = Double(t) }
            if name == "template-name", template == nil, !t.isEmpty { template = t }
            text = ""
        }
    }

    public static func formatTraceSummary(_ s: TraceSummary, path: String, sizeBytes: Int64, requestedSeconds: Int) -> String {
        var lines = ["Trace saved: \(path) (\(sizeBytes / 1_048_576) MB). Open it in Instruments for the full call tree; it is not returned here."]
        if let t = s.template { lines.append("Template: \(t)") }
        lines.append("Duration: " + (s.durationSeconds.map { String(format: "%.1f s", $0) } ?? "\(requestedSeconds) s (requested)"))
        if !s.processes.isEmpty { lines.append("Processes: " + s.processes.prefix(8).joined(separator: ", ")) }
        if !s.tables.isEmpty { lines.append("Data tables: " + s.tables.prefix(12).joined(separator: ", ")) }
        return lines.joined(separator: "\n")
    }

    // MARK: Android (perfetto, gfxinfo, meminfo)

    public static let perfettoDevicePath = "/data/misc/perfetto-traces/joiner.pftrace"

    public static func perfettoCommand(serial: String, seconds: Int, template: PerfTemplate) -> CommandSpec {
        var cats = ["sched", "freq", "idle", "am", "wm", "gfx", "view", "binder_driver", "input", "res", "dalvik"]
        if template == .alloc { cats += ["memory"] }
        let args = ["-s", serial, "shell", "perfetto", "-o", perfettoDevicePath, "-t", "\(max(1, seconds))s"] + cats
        return CommandSpec("adb", args, timeout: Double(seconds) + 120)
    }

    public struct GfxStats: Sendable, Equatable {
        public var totalFrames: Int?
        public var jankyFrames: Int?
        public var jankyPercent: Double?
        public var p50ms: Int?, p90ms: Int?, p95ms: Int?, p99ms: Int?
    }

    /// `dumpsys gfxinfo <pkg>` summary block.
    public static func parseGfxInfo(_ text: String) -> GfxStats {
        var g = GfxStats()
        func firstInt(_ s: String) -> Int? { s.split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) } }
        for raw in text.split(whereSeparator: \.isNewline) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("Total frames rendered:") { g.totalFrames = firstInt(String(l.dropFirst(22))) }
            else if l.hasPrefix("Janky frames:") {
                let rest = String(l.dropFirst(13))
                g.jankyFrames = firstInt(rest)
                if let o = rest.firstIndex(of: "("), let c = rest.firstIndex(of: "%") {
                    g.jankyPercent = Double(rest[rest.index(after: o)..<c])
                }
            }
            else if l.hasPrefix("50th percentile:") { g.p50ms = firstInt(String(l.dropFirst(16))) }
            else if l.hasPrefix("90th percentile:") { g.p90ms = firstInt(String(l.dropFirst(16))) }
            else if l.hasPrefix("95th percentile:") { g.p95ms = firstInt(String(l.dropFirst(16))) }
            else if l.hasPrefix("99th percentile:") { g.p99ms = firstInt(String(l.dropFirst(16))) }
        }
        return g
    }

    /// Total PSS in KB from `dumpsys meminfo <pkg>` (the `TOTAL PSS:` or `TOTAL` row).
    public static func parseMeminfoTotalKB(_ text: String) -> Int? {
        for raw in text.split(whereSeparator: \.isNewline) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("TOTAL PSS:") { return l.dropFirst(10).split(separator: " ").first.flatMap { Int($0) } }
            if l.hasPrefix("TOTAL ") { return l.dropFirst(6).split(separator: " ").first.flatMap { Int($0) } }
        }
        return nil
    }

    public struct LaunchTime: Sendable, Equatable { public var totalMs: Int?, waitMs: Int?, thisMs: Int?, status: String? }

    /// `am start -W` output.
    public static func parseStartW(_ text: String) -> LaunchTime {
        var t = LaunchTime()
        for raw in text.split(whereSeparator: \.isNewline) {
            let parts = raw.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "TotalTime": t.totalMs = Int(parts[1])
            case "WaitTime": t.waitMs = Int(parts[1])
            case "ThisTime": t.thisMs = Int(parts[1])
            case "Status": t.status = parts[1]
            default: break
            }
        }
        return t
    }

    /// Last line of `cmd package resolve-activity --brief <pkg>` is `pkg/.Activity`.
    public static func parseResolvedActivity(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { $0.contains("/") && !$0.contains(" ") }
    }
}

extension Perf {
    /// The pid of a running simulator app from `simctl spawn <udid> launchctl list` (`PID Status Label`,
    /// label `UIKitApplication:<bundle id>[...]`). xctrace cannot attach to a simulator app by its
    /// executable name, but takes a pid. Nil when the app is not running (its pid column is `-`).
    public static func simAppPID(launchctlList: String, bundleID: String) -> Int? {
        for line in launchctlList.split(whereSeparator: \.isNewline) {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 3, cols[2].hasPrefix("UIKitApplication:" + bundleID + "["), let pid = Int(cols[0]) else { continue }
            return pid
        }
        return nil
    }
}
