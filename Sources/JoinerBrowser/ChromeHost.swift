import Foundation

public struct BrowserMemoryReport: Sendable, Equatable {
    public var totalMB: Double
    public var processCount: Int
    public var rendererCount: Int
    /// "footprint" is physical memory as Activity Monitor counts it; "rss" over-counts shared pages.
    public var basis = "rss"
    public var summary: String {
        String(format: "Chrome uses %.0f MB (%@) across %d processes (%d renderers).", totalMB, basis, processCount, rendererCount)
    }
}

public enum ChromeError: Error, CustomStringConvertible {
    case notInstalled
    case launchFailed(String)
    public var description: String {
        switch self {
        case .notInstalled: return "Google Chrome is not installed, so the CDP browser engine is unavailable."
        case .launchFailed(let m): return "Chrome did not start: \(m)"
        }
    }
}

/// Owns one Chrome process: discovery, launch with a pipe transport, crash detection, shutdown.
///
/// A small state machine (idle, launching, running, stopping): a `connect()` that arrives while the
/// last context's shutdown is still closing Chrome waits for it, instead of launching a second Chrome
/// on the same profile that the first one's teardown then forgets.
public actor ChromeHost {
    /// The profile directory, or with `ephemeral` the parent of one fresh directory per launch.
    public let userDataDir: URL
    public let executable: URL
    /// Each launch gets its own temporary profile, deleted when that Chrome exits.
    public let ephemeral: Bool

    private struct Running {
        var pid: pid_t
        var conn: CDPConnection
        var generation: Int
        var exited: ContinuationBox<Void>
        var dataDir: URL?
    }
    private enum State {
        case idle
        case launching(Task<CDPConnection, Error>)
        case running(Running)
        case stopping(Task<Void, Never>)
    }
    private var state: State = .idle
    /// Bumped on every launch so owners can tell a relaunched browser from the old one.
    public private(set) var generation = 0
    public private(set) var crashCount = 0

    public init(executable: URL, userDataDir: URL, ephemeral: Bool = false) {
        self.executable = executable
        self.userDataDir = userDataDir
        self.ephemeral = ephemeral
    }

    // MARK: discovery

    /// Installed Chrome-family browsers, best first. Never downloads anything.
    public static func discover(home: String = NSHomeDirectory(),
                                exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        let apps = [
            ("Google Chrome", "Google Chrome"), ("Google Chrome for Testing", "Google Chrome for Testing"),
            ("Chromium", "Chromium"), ("Google Chrome Beta", "Google Chrome Beta"),
            ("Google Chrome Canary", "Google Chrome Canary"),
        ]
        for root in ["/Applications", "\(home)/Applications"] {
            for (app, bin) in apps {
                let path = "\(root)/\(app).app/Contents/MacOS/\(bin)"
                if exists(path) { return URL(fileURLWithPath: path) }
            }
        }
        return nil
    }

    public static func launchArguments(userDataDir: URL, headless: Bool = true) -> [String] {
        var a: [String] = []
        if headless { a.append("--headless=new") }
        // Memory (one agent context, one tab, screencast running; Chrome 156): 576 MB footprint in 10
        // processes before, 281 MB in 3 after. Most of it was renderers nobody uses: two component
        // extensions, a preloaded omnibox popup WebUI per browser context, a spare renderer and the
        // startup tab (closed in `closeStartupPages`). The GPU and network services run in the browser
        // process: headless only composites for screenshots and the screencast, and a crash there is
        // handled like any other Chrome crash (relaunch on next use).
        a += [
            "--remote-debugging-pipe",
            "--user-data-dir=\(userDataDir.path)",
            "--no-first-run", "--no-default-browser-check",
            "--disable-background-networking", "--disable-sync", "--disable-extensions",
            "--disable-component-extensions-with-background-pages",
            "--disable-client-side-phishing-detection", "--disable-domain-reliability",
            "--mute-audio", "--use-mock-keychain", "--password-store=basic",
            "--disable-component-update", "--disable-default-apps", "--disable-breakpad",
            "--metrics-recording-only", "--no-service-autorun",
            "--disable-features=Translate,MediaRouter,OptimizationHints,InterestFeedContentSuggestions,CalculateNativeWinOcclusion,"
                + "PreloadTopChromeWebUI,WebUIOmniboxPopup,WebUIOmniboxAimPopup,SpareRendererForSitePerProcess,BackForwardCache",
            "--enable-features=NetworkServiceInProcess2",
            "--in-process-gpu",
            "--renderer-process-limit=6",
            "--js-flags=--max-old-space-size=1024",
            "about:blank",
        ]
        return a
    }

    // MARK: lifecycle

    /// The running Chrome's pid (for tests).
    var currentPID: pid_t? {
        if case .running(let r) = state { return r.pid }
        return nil
    }

    public var isRunning: Bool {
        if case .running(let r) = state { return Spawn.isAlive(r.pid) }
        return false
    }

    /// The live connection, launching Chrome if it is not running (or crashed). Waits out a stop in progress.
    public func connect() async throws -> CDPConnection {
        while true {
            switch state {
            case .running(let r):
                if !r.conn.isClosed, Spawn.isAlive(r.pid) { return r.conn }
                await stop(r)
            case .launching(let t):
                return try await t.value
            case .stopping(let t):
                await t.value
            case .idle:
                let t = Task { try await self.launch() }
                state = .launching(t)
                return try await t.value
            }
        }
    }

    /// Runs inside the `.launching` task; leaves the state `.running` on success and `.idle` on failure.
    private func launch() async throws -> CDPConnection {
        let dir: URL
        if ephemeral {
            Self.sweepStaleRuns(in: userDataDir)
            dir = userDataDir.appendingPathComponent("run-\(getpid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
        } else {
            dir = userDataDir
        }
        func fail(_ e: Error) -> Error {
            if ephemeral { try? FileManager.default.removeItem(at: dir) }
            state = .idle
            return e
        }
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { throw fail(error) }
        var toChrome: [Int32] = [0, 0]
        var fromChrome: [Int32] = [0, 0]
        guard pipe(&toChrome) == 0 else { throw fail(ChromeError.launchFailed("pipe: \(String(cString: strerror(errno)))")) }
        guard pipe(&fromChrome) == 0 else {
            for fd in toChrome { close(fd) }
            throw fail(ChromeError.launchFailed("pipe: \(String(cString: strerror(errno)))"))
        }
        var env = ProcessInfo.processInfo.environment
        env["CHROME_LOG_FILE"] = "/dev/null"
        let newPID: pid_t
        do {
            // Chrome reads commands on fd 3 and writes replies on fd 4.
            newPID = try Spawn.start(executable: executable.path,
                                     arguments: Self.launchArguments(userDataDir: dir),
                                     environment: env, fdMap: [(toChrome[0], 3), (fromChrome[1], 4)])
        } catch {
            for fd in toChrome + fromChrome { close(fd) }
            throw fail(ChromeError.launchFailed("\(error)"))
        }
        close(toChrome[0])
        close(fromChrome[1])
        generation += 1
        let gen = generation
        let exited = ContinuationBox<Void>(oneShot: true)
        let conn = CDPConnection.make(readFD: fromChrome[0], writeFD: toChrome[1])
        let run = Running(pid: newPID, conn: conn, generation: gen, exited: exited, dataDir: ephemeral ? dir : nil)
        Spawn.onExit(pid: newPID) { [weak self] _ in
            exited.resumeAll(with: ())
            Task { await self?.processExited(generation: gen) }
        }
        do {
            _ = try await conn.send("Browser.getVersion", timeout: .seconds(20))
            await Self.closeStartupPages(conn)
        } catch {
            await stopProcess(run)
            state = .idle
            throw ChromeError.launchFailed("no answer on the debugging pipe (\(error))")
        }
        state = .running(run)
        return conn
    }

    /// Removes per-launch profiles left by a daemon that is gone (a crash skips the cleanup).
    static func sweepStaleRuns(in parent: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return }
        for n in names where n.hasPrefix("run-") {
            let pidPart = n.dropFirst(4).split(separator: "-").first.flatMap { Int32($0) }
            guard let pid = pidPart, pid != getpid(), !Spawn.isAlive(pid) else { continue }
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(n))
        }
    }

    /// Closes the tab Chrome opens at launch. Agents work in their own browser contexts (or open their
    /// own tab in a persistent profile), so it only holds a renderer. Headless Chrome keeps running with
    /// no tabs. Without the `about:blank` argument Chrome would open the New Tab page instead.
    static func closeStartupPages(_ conn: CDPConnection) async {
        guard let targets = try? await conn.send("Target.getTargets").array("targetInfos") else { return }
        for t in targets where t.string("type") == "page" {
            if let id = t.string("targetId") { _ = try? await conn.send("Target.closeTarget", ["targetId": id]) }
        }
    }

    private func processExited(generation gen: Int) async {
        guard case .running(let r) = state, r.generation == gen else { return }
        // Not asked to stop: a crash. Clean up; the next connect relaunches.
        crashCount += 1
        state = .idle
        await r.conn.terminate()
        if let d = r.dataDir { try? FileManager.default.removeItem(at: d) }
    }

    /// Asks Chrome to quit, then escalates. Safe to call when it is not running, and while it starts or stops.
    public func shutdown() async {
        while true {
            switch state {
            case .idle: return
            case .launching(let t): _ = try? await t.value
            case .stopping(let t): await t.value; return
            case .running(let r): await stop(r); return
            }
        }
    }

    private func stop(_ r: Running) async {
        let t = Task { await self.stopAndSettle(r) }
        state = .stopping(t)
        await t.value
    }

    private func stopAndSettle(_ r: Running) async {
        await stopProcess(r)
        if case .stopping = state { state = .idle }
    }

    /// Closes Chrome and waits for its exit (event driven), escalating to SIGTERM and SIGKILL on the
    /// process group. Deletes a per-launch profile afterwards.
    private func stopProcess(_ r: Running) async {
        _ = try? await r.conn.send("Browser.close", timeout: .seconds(3))
        await r.conn.terminate()
        if await !Self.wait(r.exited, timeout: .seconds(3)) {
            killpg(r.pid, SIGTERM)
            if await !Self.wait(r.exited, timeout: .seconds(2)) {
                killpg(r.pid, SIGKILL)
                _ = await Self.wait(r.exited, timeout: .seconds(2))
            }
        }
        if let d = r.dataDir { try? FileManager.default.removeItem(at: d) }
    }

    /// True when `box` fired within `timeout`.
    static func wait(_ box: ContinuationBox<Void>, timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { g in
            g.addTask { await ContinuationBox.park(on: box, cancelled: ()); return !Task.isCancelled }
            g.addTask { try? await Task.sleep(for: timeout); return false }
            let first = await g.next() ?? false
            g.cancelAll()
            return first
        }
    }

    // MARK: memory

    public func memoryReport() async -> BrowserMemoryReport? {
        guard case .running(let r) = state else { return nil }
        let p = r.pid
        guard let out = await Self.run("/bin/ps", ["-axo", "pid=,ppid=,rss=,command="]) else { return nil }
        var report = Self.parseMemory(psOutput: out, rootPID: p)
        let pids = Self.treePIDs(psOutput: out, rootPID: p)
        if let fp = await Self.run("/usr/bin/footprint", pids.map(String.init)), let total = Self.parseFootprint(fp) {
            report.totalMB = total
            report.basis = "footprint"
        }
        return report
    }

    /// Sums the per-process "Footprint: 28 MB" headers printed by /usr/bin/footprint.
    public static func parseFootprint(_ text: String) -> Double? {
        guard let re = try? NSRegularExpression(pattern: #"\[\d+\]: .*Footprint: ([0-9.]+) (KB|MB|GB|bytes)"#) else { return nil }
        let ns = text as NSString
        var total = 0.0
        var found = false
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard let v = Double(ns.substring(with: m.range(at: 1))) else { continue }
            switch ns.substring(with: m.range(at: 2)) {
            case "GB": total += v * 1024
            case "MB": total += v
            case "KB": total += v / 1024
            default: total += v / 1_048_576
            }
            found = true
        }
        return found ? total : nil
    }

    static func treePIDs(psOutput: String, rootPID: pid_t) -> [Int] {
        var kids: [Int: [Int]] = [:]
        for line in psOutput.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            if parts.count >= 3, let p = Int(parts[0]), let pp = Int(parts[1]) { kids[pp, default: []].append(p) }
        }
        var out = [Int(rootPID)]
        var i = 0
        while i < out.count { out += kids[out[i]] ?? []; i += 1 }
        return out
    }

    private static func run(_ path: String, _ arguments: [String]) async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global().async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: path)
                proc.arguments = arguments
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                do { try proc.run() } catch { cont.resume(returning: nil); return }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                cont.resume(returning: String(data: data, encoding: .utf8))
            }
        }
    }

    /// Sums RSS over the process tree under `rootPID`. Input is `ps -axo pid=,ppid=,rss=,command=`.
    public static func parseMemory(psOutput: String, rootPID: pid_t) -> BrowserMemoryReport {
        struct Row { var pid: Int; var ppid: Int; var rssKB: Int; var command: String }
        var rows: [Row] = []
        for line in psOutput.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count >= 3, let p = Int(parts[0]), let pp = Int(parts[1]), let r = Int(parts[2]) else { continue }
            rows.append(Row(pid: p, ppid: pp, rssKB: r, command: parts.count > 3 ? String(parts[3]) : ""))
        }
        var tree: Set<Int> = [Int(rootPID)]
        var grew = true
        while grew {
            grew = false
            for r in rows where tree.contains(r.ppid) && !tree.contains(r.pid) { tree.insert(r.pid); grew = true }
        }
        let mine = rows.filter { tree.contains($0.pid) }
        return BrowserMemoryReport(
            totalMB: Double(mine.reduce(0) { $0 + $1.rssKB }) / 1024,
            processCount: mine.count,
            rendererCount: mine.filter { $0.command.contains("--type=renderer") }.count)
    }
}
