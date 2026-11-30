import Foundation
import SwiftUI
import AppKit
import Observation

/// One crash report macOS wrote for the app or the daemon (`~/Library/Logs/DiagnosticReports/*.ips`).
struct CrashReport: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    var url: URL
    /// Process name from the header (`JoinerCode` or `joinerd`).
    var process: String
    var date: Date
    var appVersion: String?
    var exception: String?

    var isDaemon: Bool { process == CrashReports.daemonProcess }
}

/// Finds crash reports from earlier runs. Pure parsing lives in static functions; disk work runs off
/// the main thread. Nothing leaves the Mac: the user can only save a report bundle to a file.
enum CrashReports {
    static let appProcess = "JoinerCode"
    static let daemonProcess = "joinerd"
    static let markerKey = "crashReportsCheckedAt"
    /// Reports older than this are not worth a sheet.
    static let maxAge: TimeInterval = 7 * 24 * 3600

    static var reportDirectories: [URL] {
        let base = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/DiagnosticReports")
        return [base, base.appending(path: "Retired")]
    }

    /// `bug_type` 309 is a crash (`.ips` v2). Hangs, spins and jetsam reports use other types.
    static let crashBugType = "309"

    /// Parses an `.ips` file: one JSON header line, then a JSON body. Nil for other processes or report types.
    static func parse(_ data: Data, url: URL, processes: Set<String> = [appProcess, daemonProcess]) -> CrashReport? {
        let newline = data.firstIndex(of: 0x0A) ?? data.endIndex
        guard let header = (try? JSONSerialization.jsonObject(with: data[data.startIndex..<newline])) as? [String: Any] else { return nil }
        let name = (header["app_name"] as? String) ?? (header["name"] as? String) ?? ""
        guard processes.contains(name), (header["bug_type"] as? String) == crashBugType else { return nil }
        let date = (header["timestamp"] as? String).flatMap(parseTimestamp)
            ?? ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
        var exception: String?
        if newline < data.endIndex,
           let body = (try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...])) as? [String: Any],
           let ex = body["exception"] as? [String: Any] {
            exception = [ex["type"] as? String, ex["signal"] as? String].compactMap { $0 }.joined(separator: " ")
            if exception?.isEmpty == true { exception = nil }
        }
        return CrashReport(url: url, process: name, date: date, appVersion: header["app_version"] as? String, exception: exception)
    }

    /// "2026-03-17 10:14:19.00 -0700"
    static func parseTimestamp(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss.SS Z", "yyyy-MM-dd HH:mm:ss Z"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    /// Reports for our processes written after `since`, newest first. File names start with the process
    /// name, so other apps' reports are skipped without reading them.
    static func scan(since: Date, now: Date = .now, directories: [URL] = reportDirectories) -> [CrashReport] {
        let fm = FileManager.default
        let oldest = max(since, now.addingTimeInterval(-maxAge))
        var out: [CrashReport] = []
        for dir in directories {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where name.hasSuffix(".ips")
                && (name.hasPrefix(appProcess + "-") || name.hasPrefix(daemonProcess + "-")) {
                let url = dir.appending(path: name)
                guard let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      mod > oldest, let data = try? Data(contentsOf: url), let r = parse(data, url: url) else { continue }
                out.append(r)
            }
        }
        return out.sorted { $0.date > $1.date }
    }

    /// The last `lines` lines of a text file, reading at most `maxBytes` from its end.
    static func tail(of url: URL, lines: Int = 500, maxBytes: Int = 512 * 1024) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? h.seek(toOffset: start)
        guard let data = try? h.readToEnd() else { return nil }
        var all = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        if start > 0, !all.isEmpty { all.removeFirst() }   // likely a partial line
        return all.suffix(lines).joined(separator: "\n")
    }

    /// Plain text with versions and the reports' summaries, the first file of a saved bundle.
    static func summary(_ reports: [CrashReport], now: Date = .now) -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        var lines = [
            "JoinerCode crash report",
            "Saved: \(ISO8601DateFormatter().string(from: now))",
            "App: \(version) (\(build))",
            "macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
        ]
        if let daemon = DaemonLauncher.daemonPath() {
            let mod = (try? URL(fileURLWithPath: daemon).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            lines.append("joinerd: \(daemon)" + (mod.map { ", built \(ISO8601DateFormatter().string(from: $0))" } ?? ""))
        }
        lines.append("")
        for r in reports {
            var l = "\(r.process) crashed at \(ISO8601DateFormatter().string(from: r.date))"
            if let v = r.appVersion { l += ", version \(v)" }
            if let e = r.exception { l += ", \(e)" }
            lines.append(l + " (\(r.url.lastPathComponent))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Writes a folder with `summary.txt`, the `.ips` files and the tail of the daemon log.
    static func writeBundle(_ reports: [CrashReport], to folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(summary(reports).utf8).write(to: folder.appending(path: "summary.txt"), options: .atomic)
        for r in reports {
            let dest = folder.appending(path: r.url.lastPathComponent)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: r.url, to: dest)
        }
        if let log = tail(of: DaemonLauncher.logURL) {
            try Data(log.utf8).write(to: folder.appending(path: "joinerd-log-tail.txt"), options: .atomic)
        }
    }
}

/// Checks once per launch and holds what the sheet shows.
@MainActor
@Observable
final class CrashReportMonitor {
    static let shared = CrashReportMonitor()

    private(set) var reports: [CrashReport] = []
    var isPresented = false
    private(set) var saveError: String?
    @ObservationIgnored private var checked = false

    func checkOnce() {
        guard !checked else { return }
        checked = true
        let defaults = UserDefaults.standard
        let now = Date()
        guard defaults.object(forKey: CrashReports.markerKey) != nil else {
            // First run: nothing from before JoinerCode was set up is ours to report.
            defaults.set(now.timeIntervalSince1970, forKey: CrashReports.markerKey)
            return
        }
        let since = Date(timeIntervalSince1970: defaults.double(forKey: CrashReports.markerKey))
        Task.detached(priority: .utility) {
            let found = CrashReports.scan(since: since, now: now)
            await MainActor.run {
                // Shown once: the marker moves on whether or not the user saves a report.
                UserDefaults.standard.set(now.timeIntervalSince1970, forKey: CrashReports.markerKey)
                guard !found.isEmpty else { return }
                self.reports = found
                self.isPresented = true
            }
        }
    }

    func save() {
        let panel = NSSavePanel()
        let stamp = Self.fileStamp.string(from: reports.first?.date ?? .now)
        panel.nameFieldStringValue = "JoinerCode Crash Report \(stamp)"
        panel.prompt = "Save"
        panel.message = "Saves a folder with the crash reports, the end of the daemon log and version details."
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let list = reports
        saveError = nil
        Task.detached(priority: .userInitiated) {
            do {
                try CrashReports.writeBundle(list, to: url)
                await MainActor.run {
                    self.isPresented = false
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run { self.saveError = "Could not save the report: \(message)" }
            }
        }
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm"
        return f
    }()
}

/// "JoinerCode quit unexpectedly" with Save Report and Close.
struct CrashReportSheet: View {
    let monitor: CrashReportMonitor

    private var title: String {
        let app = monitor.reports.contains { !$0.isDaemon }, daemon = monitor.reports.contains(where: \.isDaemon)
        if app && daemon { return "JoinerCode and its daemon quit unexpectedly" }
        return daemon ? "The JoinerCode daemon quit unexpectedly" : "JoinerCode quit unexpectedly"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 28)).foregroundStyle(JC.amber)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(JC.ui(JC.Size.subheading, weight: .semibold))
                    Text(monitor.reports.contains(where: \.isDaemon)
                         ? "joinerd has been started again. Agents that were running when it stopped have ended; you can resume them from their tabs."
                         : "Your agents kept running in the background.")
                        .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondaryStrong).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(monitor.reports.prefix(5)) { r in
                    Text(line(r)).font(JC.mono(JC.Size.caption)).foregroundStyle(JC.secondary).lineLimit(1).truncationMode(.middle)
                }
                if monitor.reports.count > 5 {
                    Text("and \(monitor.reports.count - 5) more").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                }
            }
            Text("Save a report to send it along with a bug description. It stays on this Mac unless you share the file.")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            if let e = monitor.saveError { Text(e).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText) }
            HStack {
                Spacer()
                Button("Close") { monitor.isPresented = false }
                    .buttonStyle(RectButtonStyle(kind: .plain))
                    .keyboardShortcut(.cancelAction)
                Button("Save Report…") { monitor.save() }
                    .buttonStyle(RectButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 460)
        .preferredColorScheme(.dark)
    }

    private func line(_ r: CrashReport) -> String {
        let when = r.date.formatted(date: .abbreviated, time: .shortened)
        return "\(r.process) · \(when)" + (r.exception.map { " · \($0)" } ?? "")
    }
}
