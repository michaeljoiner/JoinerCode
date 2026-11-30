import Foundation
import Testing
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

/// Drives the real tool router against real simulators and emulators from a JSON script, the way an
/// agent would. Runs only when `JOINER_LIVE_TOOLS=<script.json>` is set; results go to
/// `JOINER_LIVE_OUT` (default: next to the script). Steps:
///   {"tool": "sim_list", "args": {...}}          call a tool (session "live" unless "session" is given)
///   {"sleep": 2}                                 wait
///   {"sessionEnd": "live"}                       run the router's session cleanup
///   {"capture": {"var": "regex with one group"}} store a match from the previous result's text
/// `${var}` in args is replaced by captured values and by `JOINER_LIVE_VARS` (JSON object).
@Test func runLiveDeviceToolScript() async throws {
    let env = ProcessInfo.processInfo.environment
    guard let scriptPath = env["JOINER_LIVE_TOOLS"], !scriptPath.isEmpty else { return }
    let out = URL(fileURLWithPath: env["JOINER_LIVE_OUT"] ?? (scriptPath as NSString).deletingPathExtension + "-out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let steps = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: scriptPath))) as? [[String: Any]])
    var vars: [String: String] = [:]
    if let v = env["JOINER_LIVE_VARS"], let d = try? JSONSerialization.jsonObject(with: Data(v.utf8)) as? [String: String] { vars = d }
    let project = env["JOINER_LIVE_PROJECT"]
    // The build lock already serializes heavy work; the swift test process itself would otherwise take the one heavy slot.
    let admission = AdmissionController(policy: AdmissionPolicy(maxBootedDevices: 2, maxConcurrentHeavyJobs: 4, holdAtMemoryUsedFraction: 0.97,
                                                                minFreeDiskBytes: 5_000_000_000, maxConcurrentAgents: nil))
    let router = JoinerToolRouter(admission: admission, runner: ProcessRunner(), credentials: ToolsFakeCreds(creds: nil),
                                  http: ToolsFakeHTTP(), deviceWaitTimeout: .seconds(20), heavyWaitTimeout: .seconds(600),
                                  projectRoot: { _ in project })
    var log = ""
    var lastText = ""
    for (i, step) in steps.enumerated() {
        if let s = step["sleep"] as? Double { try await Task.sleep(for: .milliseconds(Int(s * 1000))); continue }
        if let s = step["sessionEnd"] as? String { await router.sessionEnded(s); log += "[\(i)] sessionEnd \(s)\n"; continue }
        if let cap = step["capture"] as? [String: String] {
            for (k, pattern) in cap {
                if let re = try? NSRegularExpression(pattern: pattern),
                   let m = re.firstMatch(in: lastText, range: NSRange(lastText.startIndex..., in: lastText)), m.numberOfRanges > 1,
                   let r = Range(m.range(at: 1), in: lastText) { vars[k] = String(lastText[r]) }
                log += "[\(i)] capture \(k) = \(vars[k] ?? "<none>")\n"
            }
            continue
        }
        guard let tool = step["tool"] as? String else { continue }
        var argsJSON = String(decoding: try JSONSerialization.data(withJSONObject: step["args"] ?? [String: Any](), options: [.sortedKeys]), as: UTF8.self)
        for (k, v) in vars { argsJSON = argsJSON.replacingOccurrences(of: "${\(k)}", with: v) }
        let started = Date()
        let r = await router.call(sessionID: (step["session"] as? String) ?? "live", name: tool, argumentsJSON: argsJSON)
        let secs = Date().timeIntervalSince(started)
        var text = ""
        if let blocks = try? JSONSerialization.jsonObject(with: Data(r.contentJSON.utf8)) as? [[String: Any]] {
            for (j, b) in blocks.enumerated() {
                if let t = b["text"] as? String { text += t + "\n" }
                if b["type"] as? String == "image", let d = (b["data"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                    let f = out.appending(path: String(format: "%02d-%@-%d.png", i, tool, j))
                    try d.write(to: f)
                    text += "[image \(d.count) bytes -> \(f.lastPathComponent)]\n"
                }
            }
        }
        lastText = text
        log += "[\(i)] \(tool) \(argsJSON) -> \(r.ok ? "OK" : "FAIL") (\(String(format: "%.1f", secs)) s)\n" + text.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n") + "\n"
        try log.write(to: out.appending(path: "log.txt"), atomically: true, encoding: .utf8)
    }
    try log.write(to: out.appending(path: "log.txt"), atomically: true, encoding: .utf8)
}

@Suite struct IdleShutdownRouterTests {
    @Test func idleBootedSimulatorIsShutDownAndLeaseReleased() async throws {
        let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                            recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
        let runner = ToolsFakeRunner(simHandler)
        let router = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: nil), http: ToolsFakeHTTP(),
                                      deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5), idleShutdownAfter: .seconds(1))
        let r = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        #expect(r.ok)
        #expect(await admission.leases.count == 1)
        try await Task.sleep(for: .seconds(3))
        #expect(await admission.leases.isEmpty)
        #expect(runner.calls.contains { $0.arguments.contains("shutdown") && $0.arguments.contains("AAAA") })
    }

    @Test func toolUseKeepsDeviceAlive() async throws {
        let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                            recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
        let router = JoinerToolRouter(admission: admission, runner: ToolsFakeRunner(simHandler), credentials: ToolsFakeCreds(creds: nil),
                                      http: ToolsFakeHTTP(), deviceWaitTimeout: .milliseconds(300), heavyWaitTimeout: .seconds(5),
                                      idleShutdownAfter: .seconds(2))
        _ = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        for _ in 0..<3 {
            try await Task.sleep(for: .seconds(1))
            _ = await router.call(sessionID: "s1", name: "sim_list", argumentsJSON: "{}")
        }
        #expect(await admission.leases.count == 1)
    }
}
