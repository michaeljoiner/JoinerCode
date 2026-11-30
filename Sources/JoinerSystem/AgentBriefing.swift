import Foundation
import JoinerProtocol

/// Compact status text for agents (returned by the MCP `system_status` tool).
public enum AgentBriefing {
    /// `holderName` turns a session id into "<agent title> (<project name>)"; ids it cannot resolve stay as ids.
    public static func text(for s: SystemSnapshot, policy: AdmissionPolicy,
                            holderName: (SessionID) -> String? = { _ in nil }) -> String {
        func who(_ id: SessionID) -> String { holderName(id) ?? id }
        var lines: [String] = []
        let usedPct = s.memoryTotalBytes > 0 ? Int((Double(s.memoryUsedBytes) / Double(s.memoryTotalBytes) * 100).rounded()) : 0
        lines.append("Memory: \(AdmissionController.gib(s.memoryUsedBytes)) of \(AdmissionController.gibRound(s.memoryTotalBytes)) GB used (\(usedPct)%), pressure \(s.memoryPressure.rawValue)")
        lines.append("CPU: \(Int((s.cpuUsage * 100).rounded()))% busy, load \(String(format: "%.1f", s.loadAverage1m))")
        lines.append("Swap: \(AdmissionController.gb(s.swapUsedBytes)) GB used")
        lines.append("Disk: \(AdmissionController.gb(s.diskFreeBytes)) GB free (floor \(AdmissionController.gbRound(policy.minFreeDiskBytes)) GB)")
        lines.append("Thermal: \(s.thermal.rawValue)")

        // With simslim the cap follows measured memory (snapshot's maxDevices); without it, the policy's.
        let cap = s.simslimInstalled == true ? s.maxDevices : policy.maxBootedDevices
        var dev = "Devices: \(s.devices.count)/\(cap) booted"
        if !s.devices.isEmpty {
            dev += " (" + s.devices.map { d in
                let mode = [d.simMode, d.memoryBytes.map { AdmissionController.gib($0) + " GB" }].compactMap { $0 }.joined(separator: " ")
                return "\(d.name) [\(d.platform.rawValue)\(mode.isEmpty ? "" : ", " + mode)] "
                    + (d.holderSessionID.map { "held by \(who($0))" } ?? "not leased")
            }.joined(separator: "; ") + ")"
        }
        if s.simslimInstalled == true {
            dev += ". Simulators run slim (simslim) however they boot, scripts and xcodebuild included. In scripts use "
                + "`joiner sim boot <udid>` (and `joiner sim fold <udid> open` to open an iPhone Duo); when one needs stock, call sim_mode with mode stock or set the project to stock"
        }
        lines.append(dev)

        lines.append(heavyJobsLine(for: s, policy: policy, holderName: holderName))

        lines.append("Verdict: \(s.verdict.level.rawValue)" + (s.verdict.reasons.isEmpty ? "" : " - " + s.verdict.reasons.joined(separator: "; ")))
        lines.append(instruction(for: s.verdict.level))
        return lines.joined(separator: "\n")
    }

    /// "Heavy jobs: 1 running ["./ship.sh" (other) by Agent 1 (bible), 26 min of about 90], 2 queued [...]".
    /// Also sent with a still-queued heavy_job_begin, so a waiting agent knows what it waits on.
    public static func heavyJobsLine(for s: SystemSnapshot, policy: AdmissionPolicy,
                                     holderName: (SessionID) -> String? = { _ in nil }) -> String {
        func who(_ id: SessionID) -> String { holderName(id) ?? id }
        let running = s.heavyJobs.filter { $0.phase == .running }
        let queued = s.heavyJobs.filter { $0.phase == .queued }
        if running.isEmpty && queued.isEmpty {
            return "Heavy jobs: none running (\(limitPhrase(policy)))"
        } else {
            // Who holds the slot, what for, how long so far and how long they expected: enough to tell a
            // long job from a forgotten one without guessing from ps.
            let r = running.map { j in
                let mins = Int(s.timestamp.timeIntervalSince(j.startedAt) / 60)
                return "\"\(j.command)\" (\(j.kind.rawValue))" + (j.sessionID.map { " by \(who($0))" } ?? "")
                    + ", \(mins) min" + (j.expectedMinutes.map { " of about \($0)" } ?? "")
            }.joined(separator: "; ")
            let q = queued.compactMap { j in j.sessionID.map { who($0) } }
            return "Heavy jobs: \(running.count) running" + (r.isEmpty ? "" : " [\(r)]") + ", \(queued.count) queued"
                + (q.isEmpty ? "" : " [\(q.joined(separator: ", "))]") + " (\(limitPhrase(policy)))"
        }
    }

    /// "limit 1", or for the shared pool "up to 2 at once by memory".
    static func limitPhrase(_ policy: AdmissionPolicy) -> String {
        policy.heavyJobMode == .shared ? "up to \(policy.heavyJobLimit) at once by memory" : "limit \(policy.heavyJobLimit)"
    }

    public static func instruction(for level: AdmissionVerdict.Level) -> String {
        switch level {
        case .go: "OK to start work. Still run one heavy build at a time and shut down simulators you no longer need."
        case .caution: "Be frugal: avoid starting new builds, encodes or simulators unless necessary, and prefer incremental or targeted builds."
        case .hold: "Do not start builds, encodes or simulators now. To wait for the build slot, call heavy_job_begin once: it takes the slot, or queues you and you get a message when it is yours. For memory, heat or disk, call wait_for_resources."
        }
    }

    public static func json(for snapshot: SystemSnapshot) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .prettyPrinted]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(snapshot) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
