import Foundation

public enum AppLogLevel: String, Sendable, CaseIterable { case error, warning, info, debug }

public enum AppLogs {
    // MARK: Command construction

    static func quote(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Predicate for `log show`. Matches the app's subsystem (bundle id and anything below it) or its process name.
    public static func iosPredicate(subsystem: String?, process: String?, level: AppLogLevel) -> String? {
        var scope: [String] = []
        if let s = subsystem, !s.isEmpty { scope.append("subsystem BEGINSWITH \"\(quote(s))\"") }
        if let p = process, !p.isEmpty { scope.append("process == \"\(quote(p))\"") }
        var parts: [String] = []
        if !scope.isEmpty { parts.append("(" + scope.joined(separator: " OR ") + ")") }
        // OSLog has no "warning" type: warning means default, error and fault, so only info and debug are excluded (by omitting the flags).
        if level == .error { parts.append("(messageType == error OR messageType == fault)") }
        return parts.isEmpty ? nil : parts.joined(separator: " AND ")
    }

    public static func iosCommand(udid: String, subsystem: String?, process: String?, level: AppLogLevel, sinceSeconds: Int) -> CommandSpec {
        var args = ["simctl", "spawn", udid, "log", "show", "--last", "\(max(1, sinceSeconds))s", "--style", "compact"]
        if level == .info || level == .debug { args.append("--info") }
        if level == .debug { args.append("--debug") }
        if let p = iosPredicate(subsystem: subsystem, process: process, level: level) { args += ["--predicate", p] }
        return CommandSpec("xcrun", args, timeout: 60)
    }

    public static func androidPriority(_ level: AppLogLevel) -> String {
        switch level { case .error: "E"; case .warning: "W"; case .info: "I"; case .debug: "D" }
    }

    /// `logcat -d` dumps the buffer and exits. With a pid it filters to that process; otherwise the caller greps for the package.
    public static func androidCommand(serial: String, pid: String?, level: AppLogLevel) -> CommandSpec {
        var args = ["-s", serial, "logcat", "-d", "-v", "threadtime"]
        if let pid, !pid.isEmpty { args.append("--pid=\(pid)") }
        args.append("*:\(androidPriority(level))")
        return CommandSpec("adb", args, timeout: 60)
    }

    // MARK: Output shaping

    /// Drops the timestamp, pid and thread fields so that repeats of one message share a key.
    static func dedupeKey(_ line: String) -> String {
        var s = line
        s = s.replacingOccurrences(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+[+-]\d+\s+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+\s+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"^\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+\s+\d+\s+\d+\s+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[\d+:[0-9a-fA-F]+\]"#, with: "", options: .regularExpression)
        return s
    }

    /// Filters by `grep` (case-insensitive), collapses repeats into `(xN)`, trims long lines and keeps the newest `maxLines`.
    public static func compact(_ text: String, grep: String? = nil, maxLines: Int = 120, maxLineChars: Int = 300) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        var first: [String: String] = [:]
        for sub in text.split(whereSeparator: \.isNewline) {
            let line = String(sub)
            if line.hasPrefix("Filtering the log data") || line.hasPrefix("Timestamp ") || line.hasPrefix("--------- beginning of") { continue }
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            if let g = grep, !g.isEmpty, !line.localizedCaseInsensitiveContains(g) { continue }
            let key = dedupeKey(line)
            if counts[key] == nil { order.append(key); first[key] = line }
            counts[key, default: 0] += 1
        }
        if order.isEmpty { return "" }
        var rows = order.map { key -> String in
            var l = first[key] ?? key
            if l.count > maxLineChars { l = String(l.prefix(maxLineChars)) + "..." }
            let n = counts[key] ?? 1
            return n > 1 ? "\(l) (x\(n))" : l
        }
        var note = ""
        if rows.count > maxLines { note = "(\(rows.count - maxLines) older distinct lines omitted)\n"; rows = Array(rows.suffix(maxLines)) }
        return note + rows.joined(separator: "\n")
    }
}

// MARK: Crash reports

public struct CrashEntry: Sendable, Equatable {
    public var id: String
    public var path: String?
    public var date: Date?
    public var process: String
    public var summary: String
}

public struct CrashDetail: Sendable, Equatable {
    public var title: String
    public var lines: [String]
}

public enum CrashReports {
    // iOS

    /// Host reports (simulator crashes land here too) and the simulator's own CrashReporter folder.
    public static func iosDirectories(udid: String?, home: String = NSHomeDirectory()) -> [String] {
        var d = [home + "/Library/Logs/DiagnosticReports"]
        if let udid, !udid.isEmpty { d.append(home + "/Library/Developer/CoreSimulator/Devices/\(udid)/data/Library/Logs/CrashReporter") }
        return d
    }

    public static func listIOS(directories: [String], bundleID: String, process: String?, limit: Int = 15) -> [CrashEntry] {
        let fm = FileManager.default
        var found: [(path: String, date: Date)] = []
        for dir in directories {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".ips") || name.hasSuffix(".crash") {
                let p = dir + "/" + name
                let d = ((try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date) ?? .distantPast
                found.append((p, d))
            }
        }
        found.sort { $0.date > $1.date }
        var out: [CrashEntry] = []
        for f in found {
            guard let head = readPrefix(f.path, bytes: 65_536) else { continue }
            let name = ((f.path as NSString).lastPathComponent as NSString).deletingPathExtension
            let proc = process ?? ""
            let matches = bundleID.isEmpty || head.contains(bundleID) || (!proc.isEmpty && name.hasPrefix(proc + "-")) || (!proc.isEmpty && head.contains("\"procName\":\"\(proc)\""))
            guard matches else { continue }
            let s = summarizeIPS(head)
            out.append(CrashEntry(id: name, path: f.path, date: f.date, process: s?.process ?? String(name.split(separator: "-").first ?? ""),
                                  summary: s?.oneLine ?? "(unreadable header)"))
            if out.count >= limit { break }
        }
        return out
    }

    static func readPrefix(_ path: String, bytes: Int) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: bytes) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    /// Finds a report by id (file stem) in the known folders. Rejects ids that could escape them.
    public static func resolveIOS(id: String, directories: [String]) -> String? {
        guard !id.isEmpty, !id.contains("/"), !id.contains("..") else { return nil }
        for dir in directories { for ext in ["ips", "crash"] {
            let p = "\(dir)/\(id).\(ext)"
            if FileManager.default.fileExists(atPath: p) { return p }
        } }
        return nil
    }

    struct IPSSummary { var process: String; var oneLine: String }

    /// `.ips` is a JSON header line followed by a JSON body. Older `.crash` files are plain text.
    static func splitIPS(_ text: String) -> (header: [String: Any]?, body: [String: Any]?) {
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = parts.first else { return (nil, nil) }
        func obj(_ s: Substring) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] }
        let header = obj(first)
        if parts.count == 2, let body = obj(parts[1]) { return (header, body) }
        if header != nil, parts.count == 1 { return (header, header) }
        return (header, nil)
    }

    static func summarizeIPS(_ text: String) -> IPSSummary? {
        let (header, body) = splitIPS(text)
        let h = header ?? [:], b = body ?? [:]
        let proc = (b["procName"] as? String) ?? (h["app_name"] as? String) ?? (h["name"] as? String)
        var bits: [String] = []
        if let ex = b["exception"] as? [String: Any] {
            bits.append([ex["type"] as? String, ex["signal"] as? String].compactMap { $0 }.joined(separator: " "))
        }
        if let t = b["termination"] as? [String: Any], let r = t["reason"] as? String { bits.append(r) }
        if let ts = h["timestamp"] as? String { bits.append(ts) }
        guard let proc else {
            if text.contains("Exception Type:") {
                let line = text.split(separator: "\n").first { $0.hasPrefix("Exception Type:") }.map(String.init) ?? ""
                return IPSSummary(process: "", oneLine: line)
            }
            return nil
        }
        return IPSSummary(process: proc, oneLine: bits.filter { !$0.isEmpty }.joined(separator: " | "))
    }

    /// Exception, termination, version, the crashed thread's top frames and the last exception backtrace when there is one.
    public static func detailIOS(text: String, maxFrames: Int = 12) -> CrashDetail {
        let (header, body) = splitIPS(text)
        guard let b = body else { return detailLegacyCrash(text: text, maxFrames: maxFrames) }
        let h = header ?? [:]
        var lines: [String] = []
        let proc = (b["procName"] as? String) ?? (h["app_name"] as? String) ?? "?"
        if let info = b["bundleInfo"] as? [String: Any] {
            lines.append("App: \(info["CFBundleIdentifier"] as? String ?? proc) \(info["CFBundleShortVersionString"] as? String ?? "") (\(info["CFBundleVersion"] as? String ?? "?"))")
        }
        if let os = (h["os_version"] as? String) ?? ((b["osVersion"] as? [String: Any])?["train"] as? String) { lines.append("OS: \(os)") }
        if let ts = (b["captureTime"] as? String) ?? (h["timestamp"] as? String) { lines.append("Time: \(ts)") }
        if let ex = b["exception"] as? [String: Any] {
            lines.append("Exception: " + [ex["type"], ex["signal"], ex["subtype"]].compactMap { $0 as? String }.joined(separator: ", "))
        }
        if let t = b["termination"] as? [String: Any] {
            let reason = [t["namespace"], t["reason"]].compactMap { $0 as? String }.joined(separator: ": ")
            if !reason.isEmpty { lines.append("Termination: \(reason)") }
        }
        if let asi = b["asi"] as? [String: Any] {
            for (k, v) in asi.sorted(by: { $0.key < $1.key }) { lines.append("Info \(k): \((v as? [String]) .map { $0.joined(separator: " ") } ?? "\(v)")".prefix(300).description) }
        }
        let images = (b["usedImages"] as? [[String: Any]]) ?? []
        func frames(_ arr: [[String: Any]]) -> [String] {
            arr.prefix(maxFrames).enumerated().map { i, f in
                let idx = f["imageIndex"] as? Int
                let image = idx.flatMap { $0 < images.count ? images[$0]["name"] as? String : nil } ?? "?"
                let sym = (f["symbol"] as? String) ?? "0x" + String((f["imageOffset"] as? Int) ?? 0, radix: 16)
                let loc = (f["symbolLocation"] as? Int).map { "+\($0)" } ?? ""
                let src = (f["sourceFile"] as? String).map { " \($0):\((f["sourceLine"] as? Int) ?? 0)" } ?? ""
                return "  #\(i) \(sym)\(loc) (\(image))\(src)"
            }
        }
        if let last = b["lastExceptionBacktrace"] as? [[String: Any]], !last.isEmpty {
            lines.append("Last exception backtrace (top \(min(maxFrames, last.count)) of \(last.count)):")
            lines += frames(last)
        }
        let threads = (b["threads"] as? [[String: Any]]) ?? []
        let fault = (b["faultingThread"] as? Int) ?? threads.firstIndex { ($0["triggered"] as? Bool) == true } ?? 0
        if fault < threads.count, let fr = threads[fault]["frames"] as? [[String: Any]] {
            let q = (threads[fault]["queue"] as? String).map { " (queue \($0))" } ?? ""
            lines.append("Crashed thread \(fault)\(q), top \(min(maxFrames, fr.count)) of \(fr.count) frames:")
            lines += frames(fr)
        }
        return CrashDetail(title: proc, lines: lines)
    }

    static func detailLegacyCrash(text: String, maxFrames: Int) -> CrashDetail {
        let all = text.components(separatedBy: "\n")
        var lines: [String] = []
        for key in ["Process:", "Identifier:", "Version:", "Date/Time:", "OS Version:", "Exception Type:", "Exception Codes:", "Termination Reason:"] {
            if let l = all.first(where: { $0.hasPrefix(key) }) { lines.append(l) }
        }
        if let i = all.firstIndex(where: { $0.hasPrefix("Thread ") && $0.hasSuffix("Crashed:") }) {
            lines.append(all[i])
            lines += all[(i + 1)...].prefix(while: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).prefix(maxFrames)
        }
        return CrashDetail(title: "crash report", lines: lines.isEmpty ? ["(could not parse this report)"] : lines)
    }

    // Android

    public struct AndroidCrash: Sendable, Equatable {
        public var index: Int            // 1 is the newest
        public var time: String
        public var process: String
        public var headline: String
        public var frames: [String]
    }

    /// Splits `logcat -b crash -d -v threadtime` output into crashes. Newest first, optionally limited to one package.
    public static func parseAndroidCrashes(_ logcat: String, package: String?) -> [AndroidCrash] {
        var groups: [[String]] = []
        var cur: [String] = []
        func flush() { if !cur.isEmpty { groups.append(cur); cur = [] } }
        for sub in logcat.split(whereSeparator: \.isNewline) {
            let line = String(sub)
            if line.hasPrefix("--------- beginning") { continue }
            let msg = androidMessage(line)
            if msg.hasPrefix("FATAL EXCEPTION") || msg.hasPrefix("*** *** ***") { flush() }
            cur.append(line)
        }
        flush()
        var crashes: [AndroidCrash] = []
        for g in groups.reversed() {
            let text = g.joined(separator: "\n")
            if let p = package, !p.isEmpty, !text.contains(p) { continue }
            let msgs = g.map(androidMessage)
            let process = msgs.first { $0.hasPrefix("Process:") }.map { $0.dropFirst(8).split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? "" }
                ?? msgs.first { $0.hasPrefix("Cmdline:") }.map { String($0.dropFirst(8)).trimmingCharacters(in: .whitespaces) } ?? package ?? "?"
            var headline = ""
            if let i = msgs.firstIndex(where: { $0.hasPrefix("Process:") }), i + 1 < msgs.count { headline = msgs[i + 1] }
            else if let s = msgs.first(where: { $0.hasPrefix("signal ") }) { headline = s }
            else if let f = msgs.first { headline = f }
            let frames = msgs.filter { $0.hasPrefix("at ") || $0.hasPrefix("#") || $0.contains(" pc ") }
            let time = g.first.map { String($0.prefix(18)) } ?? ""
            crashes.append(AndroidCrash(index: crashes.count + 1, time: time, process: process, headline: headline, frames: frames))
        }
        return crashes
    }

    /// Text after the `E Tag:` part of a threadtime line.
    static func androidMessage(_ line: String) -> String {
        let s = line.replacingOccurrences(of: #"^\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+\s+\d+\s+\d+\s+[VDIWEF]\s+[^:]*:\s?"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    public static func androidDetail(_ c: AndroidCrash, maxFrames: Int = 12) -> CrashDetail {
        var lines = ["Time: \(c.time)", "Process: \(c.process)", c.headline]
        lines.append("Top frames (\(min(maxFrames, c.frames.count)) of \(c.frames.count)):")
        lines += c.frames.prefix(maxFrames).map { "  " + $0 }
        return CrashDetail(title: c.process, lines: lines)
    }
}
