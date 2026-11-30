import Foundation
import JoinerProtocol

/// Reads the output of `RemoteScripts.probe` (sections `@@home`, `@@lock`, `@@xcode`, `@@batt`, `@@therm`,
/// `@@mem`, `@@df`) into a `BuildHostHealth`. Each tool's output has its own parser so each is tested
/// against real samples.
public enum BuildHostHealthParser {
    public static func sections(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        var current: String?
        var lines: [Substring] = []
        func flush() { if let c = current { out[c] = lines.joined(separator: "\n") } }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("@@") {
                flush()
                current = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                lines = []
            } else if current != nil {
                lines.append(line)
            }
        }
        flush()
        return out
    }

    public static func parse(name: String, output: String, localXcode: (version: String?, build: String?)? = nil,
                             now: Date = Date()) -> BuildHostHealth {
        let s = sections(output)
        guard s["end"] != nil else {
            return BuildHostHealth(name: name, reachable: false, checkedAt: now, error: "the build Mac's answer was cut off")
        }
        var h = BuildHostHealth(name: name, reachable: true, checkedAt: now)
        h.home = s["home"].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        if let lock = s["lock"] {
            let kv = keyValues(lock)
            if kv["pid"] != nil {
                h.busyWith = kv["label"].flatMap { $0.isEmpty ? nil : $0 } ?? "a job"
                h.busySince = kv["since"].flatMap(TimeInterval.init).map { Date(timeIntervalSince1970: $0) }
            }
        }
        let osLines = (s["os"] ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let os = osLines.first.flatMap { ["mac", "linux", "windows"].contains($0) ? $0 : nil } ?? "mac"
        h.os = os
        h.osVersion = osLines.dropFirst().first.flatMap { $0.isEmpty ? nil : $0 }
        if let cpu = s["cpu"].map(keyValues) {
            h.cpuCount = cpu["count"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0 > 0 ? $0 : nil }
            if let pct = cpu["loadpct"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                h.cpuLoadPercent = min(100, max(0, pct))
            } else if let l = cpu["load1"].flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }), let n = h.cpuCount {
                h.cpuLoadPercent = min(100, max(0, Int((l / Double(n) * 100).rounded())))
            }
        }
        var tools: [String: String] = [:]
        if let x = s["xcode"].flatMap(xcode) { h.xcodeVersion = x.version; h.xcodeBuild = x.build; tools["xcode"] = x.version }
        for (name, raw) in keyValues(s["tools"] ?? "") { tools[name] = toolVersion(raw) }
        h.tools = tools.isEmpty ? nil : tools
        if let b = s["batt"].flatMap(battery) { h.onACPower = b.onAC; h.batteryPercent = b.percent }
        else if let kv = s["batt"].map(keyValues), let ac = kv["ac"] {
            h.onACPower = ac.trimmingCharacters(in: .whitespaces) != "0"
            h.batteryPercent = kv["pct"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        }
        if let t = s["therm"] { h.thermal = thermal(t) }
        if let m = s["mem"].flatMap(memory) { h.memoryFreePercent = m.freePercent; h.memoryTotalBytes = m.totalBytes }
        if let d = s["df"].flatMap(freeDisk) { h.freeDiskBytes = d }
        if let m = s["mirror"].flatMap({ $0.split(separator: "\n").first }).flatMap({ UInt64($0.trimmingCharacters(in: .whitespaces)) }) {
            // Mac and Linux report 1 KB blocks, Windows bytes (marked by a Windows host).
            h.mirrorBytes = os == "windows" ? m : m * 1024
        }

        if os == "mac", h.xcodeVersion == nil { h.warnings.append("Xcode isn't set up there (xcodebuild -version failed)") }
        if os == "mac", let note = xcodeNote(local: localXcode, remoteVersion: h.xcodeVersion, remoteBuild: h.xcodeBuild) { h.warnings.append(note) }
        if let d = h.freeDiskBytes, d < 20 * 1_073_741_824 { h.warnings.append("\(d / 1_073_741_824) GB free on disk") }
        return h
    }

    /// A note when the build Mac's Xcode isn't this Mac's. Informational only (warnings never make a host
    /// unhealthy); a different major version is called out more strongly than a minor one.
    public static func xcodeNote(local: (version: String?, build: String?)?, remoteVersion rv: String?, remoteBuild rb: String?) -> String? {
        guard let local, let lv = local.version, let rv else { return nil }
        guard lv != rv || (local.build != nil && rb != nil && local.build != rb) else { return nil }
        let there = "Xcode \(rv)\(rb.map { " (\($0))" } ?? "") there, \(lv)\(local.build.map { " (\($0))" } ?? "") here"
        let major = { (v: String) in v.split(separator: ".").first.map(String.init) }
        return major(lv) == major(rv) ? there + " (same major version; usually fine)" : there + ": a different major version, so builds may differ"
    }

    static func keyValues(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            out[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return out
    }

    /// `xcodebuild -version`: "Xcode 27.1\nBuild version 27A9275".
    public static func xcode(_ text: String) -> (version: String, build: String?)? {
        var version: String?, build: String?
        for line in text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("Xcode "), version == nil { version = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            if line.hasPrefix("Build version ") { build = String(line.dropFirst(14)).trimmingCharacters(in: .whitespaces) }
        }
        guard let version, !version.isEmpty, version.first?.isNumber == true else { return nil }
        return (version, build)
    }

    /// `pmset -g batt`: "Now drawing from 'AC Power'" and, on a laptop, " -InternalBattery-0 (id=…)\t97%; charging; …".
    public static func battery(_ text: String) -> (onAC: Bool, percent: Int?)? {
        var onAC: Bool?
        var percent: Int?
        for line in text.split(separator: "\n") {
            if line.contains("drawing from") {
                if line.contains("'AC Power'") { onAC = true } else if line.contains("'Battery Power'") || line.contains("'UPS Power'") { onAC = false }
            }
            if percent == nil, line.contains("InternalBattery"), let pct = line.firstRange(of: "%") {
                let digits = line[..<pct.lowerBound].reversed().prefix { $0.isNumber }
                percent = Int(String(digits.reversed()))
            }
        }
        return onAC.map { ($0, percent) }
    }

    /// `pmset -g therm`: "nominal" when no warning is recorded and the CPU runs at full speed, "throttled"
    /// when `CPU_Speed_Limit` is under 100, "warning" when a thermal warning level is set.
    public static func thermal(_ text: String) -> String {
        var state = "nominal"
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("cpu_speed_limit"), let v = line.split(separator: "=").last.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), v < 100 {
                if state == "nominal" { state = "throttled" }
            }
            if lower.contains("thermal warning level"), !lower.contains("no thermal warning") {
                // "Thermal warning level set to 0." means nominal again.
                let level = line.split(whereSeparator: { !$0.isNumber }).last.flatMap { Int($0) }
                if level.map({ $0 > 0 }) ?? true { state = "warning" }
            }
        }
        return state
    }

    /// `memory_pressure -Q`: "The system has 8589934592 (…)" and "System-wide memory free percentage: 63%".
    public static func memory(_ text: String) -> (freePercent: Int?, totalBytes: UInt64?)? {
        var free: Int?, total: UInt64?
        var kbTotal: UInt64?, kbAvail: UInt64?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("MemTotal:") { kbTotal = UInt64(line.dropFirst(9).drop { $0 == " " }.prefix { $0.isNumber }) }
            if line.hasPrefix("MemAvailable:") { kbAvail = UInt64(line.dropFirst(13).drop { $0 == " " }.prefix { $0.isNumber }) }
            if line.contains("free percentage"), let colon = line.lastIndex(of: ":") {
                free = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: ""))
            }
            if line.hasPrefix("The system has ") {
                total = UInt64(line.dropFirst(15).prefix { $0.isNumber })
            }
        }
        if let t = kbTotal, t > 0 {
            total = t * 1024
            if let a = kbAvail { free = Int(min(100, a * 100 / t)) }
        }
        return free == nil && total == nil ? nil : (free, total)
    }

    /// `df -k <path>`: the Available column of the last line, in 1024-byte blocks.
    public static func freeDisk(_ text: String) -> UInt64? {
        // Windows reports "free_bytes=N".
        if let line = text.split(separator: "\n").first(where: { $0.hasPrefix("free_bytes=") }) {
            return UInt64(line.dropFirst(11).trimmingCharacters(in: .whitespaces))
        }
        let lines = text.split(separator: "\n").filter { !$0.hasPrefix("Filesystem") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let last = lines.last else { return nil }
        let cols = last.split(whereSeparator: { $0 == " " || $0 == "\t" })
        // Filesystem 1024-blocks Used Available Capacity … ; a long device name can't hold a space here.
        guard cols.count >= 4, let avail = UInt64(cols[3]) else { return nil }
        return avail * 1024
    }
}

extension BuildHostHealthParser {
    /// The first version number in a tool's output line ("cargo 1.78.0 (abc)" gives "1.78.0"), or "found".
    public static func toolVersion(_ raw: String) -> String {
        var cur = ""
        for ch in raw + " " {
            if ch.isNumber || (ch == "." && !cur.isEmpty) { cur.append(ch); continue }
            let t = cur.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if t.contains(".") { return t }
            cur = ""
        }
        return "found"
    }
}
