import Foundation
import JoinerProtocol
import Synchronization

/// The build computer subsystem as the daemon sees it: saved hosts with health, jobs with logs, host
/// editing, the connection test and mirror cleanup. A thin layer over `BuildHostService`.
public final class BuildCompute: BuildComputeProvider {
    public let service: BuildHostService
    private final class Slot: Sendable {
        let value = Mutex<BuildComputeObserver?>(nil)
    }
    private let slot = Slot()

    public init(service: BuildHostService) {
        self.service = service
        let box = slot
        service.onHealthChange.withLock { slotFn in
            slotFn = { [weak service] in
                guard let service, let o = box.value.withLock({ $0 }) else { return }
                let cache = service.healthCache.withLock { $0 }
                o.hostsChanged(service.hosts().map {
                    BuildHostState(host: $0, health: cache[$0.name], activeJobID: service.jobs.activeJob(host: $0.name)?.id)
                })
            }
        }
    }

    public var supportRoot: URL { service.supportRoot }

    // MARK: Reading

    public func snapshot() -> (hosts: [BuildHostState], jobs: [RemoteJob]) {
        (states(), service.jobs.jobs(limit: RemoteJobCenter.keep))
    }

    private func states() -> [BuildHostState] {
        let cache = service.healthCache.withLock { $0 }
        return service.hosts().map { h in
            BuildHostState(host: h, health: cache[h.name], activeJobID: service.jobs.activeJob(host: h.name)?.id)
        }
    }

    public func hostStates(refresh: Bool) async -> [BuildHostState] {
        let list = service.hosts()
        await withTaskGroup(of: Void.self) { g in
            for h in list where h.enabled || refresh {
                g.addTask { _ = await self.service.health(of: h, maxAge: refresh ? 0 : BuildHostService.freshFor, withMirror: refresh) }
            }
        }
        return states()
    }

    public func jobs(limit: Int?) -> [RemoteJob] { service.jobs.jobs(limit: limit) }

    public func log(jobID: String, fromByte: Int) -> RemoteJobLogChunk? { service.jobs.log(jobID, fromByte: fromByte) }

    public func cancel(jobID: String) -> Bool { service.jobs.cancel(jobID) }

    public func observe(_ o: BuildComputeObserver?) {
        slot.value.withLock { $0 = o }
        guard let o else { service.jobs.observe(nil); return }
        service.jobs.observe(BuildComputeObserver(
            hostsChanged: o.hostsChanged,
            jobChanged: { [weak self] job in
                o.jobChanged(job)
                if let self { o.hostsChanged(self.states()) }
            },
            jobOutput: o.jobOutput))
    }

    private func changed() { slot.value.withLock { $0 }?.hostsChanged(states()) }

    // MARK: Editing

    public func upsert(_ host: BuildHost) async throws {
        var h = host
        if let problem = h.validationProblem { throw BuildHostError(problem) }
        var file = BuildHostsFile.load(from: service.fileURL)
        // A changed address or login means the OS has to be found again.
        if let old = file.host(named: h.name), old.hostname != h.hostname || old.port != h.port || old.user != h.user {
            if host.os == old.os { h.os = nil; h.shell = nil }
        }
        file.upsert(h)
        try file.write(to: service.fileURL)
        await service.forget(h.name)
        if let t = service.transport as? SSHTransport { await t.closeConnection(h) }
        changed()
        if h.enabled { Task { _ = await self.service.health(of: h, maxAge: 0) } }
    }

    public func remove(name: String) async throws {
        var file = BuildHostsFile.load(from: service.fileURL)
        guard let h = file.host(named: name) else { throw BuildHostError("No build computer named \(name).") }
        file.remove(named: name)
        try file.write(to: service.fileURL)
        await service.forget(name)
        if let t = service.transport as? SSHTransport { await t.closeConnection(h) }
        changed()
    }

    /// Makes `~/.ssh/joinercode_buildhost` (or returns the one there) and its public line.
    public func generateKey() async throws -> BuildHostKey {
        let path = (BuildHost.defaultKeyPath as NSString).expandingTildeInPath
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let r = try await RemoteCommand.run(["/usr/bin/ssh-keygen", "-t", "ed25519", "-N", "", "-C", "joinercode-build-host", "-f", path],
                                                timeout: .seconds(30))
            guard r.exitCode == 0 else { throw BuildHostError("ssh-keygen failed: " + String(r.stderrText.suffix(300))) }
        }
        guard let pub = try? String(contentsOfFile: path + ".pub", encoding: .utf8) else {
            throw BuildHostError("The key at \(path) has no .pub file next to it.")
        }
        return BuildHostKey(keyPath: BuildHost.defaultKeyPath, publicKey: pub.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Test

    /// Visible steps: reach it, sign in, find its shell, read its tools, check disk and the mirror folder.
    public func test(name: String) async -> [BuildHostCheckStep] {
        guard var host = BuildHostsFile.load(from: service.fileURL).host(named: name) else {
            return [BuildHostCheckStep(id: "reach", title: "Find the computer", ok: false, detail: "No build computer named \(name).")]
        }
        if let problem = host.validationProblem {
            return [BuildHostCheckStep(id: "reach", title: "Check the settings", ok: false, detail: problem)]
        }
        var steps: [BuildHostCheckStep] = []
        let transport = service.transport
        let detection: BuildHostService.Detection
        if let os = host.os.flatMap(HostOS.init(rawValue:)) { detection = .found(os) } else {
            do { detection = try await BuildHostService.detectOS(host, transport: transport) } catch {
                return [BuildHostCheckStep(id: "reach", title: "Reach the computer", ok: false, detail: "\(error)")]
            }
        }
        if case .unreachable(let why) = detection {
            let lower = why.lowercased()
            let reached = lower.contains("refused the key")
            steps.append(BuildHostCheckStep(id: "reach", title: "Reach \(host.address)", ok: reached, detail: reached ? nil : why))
            if reached { steps.append(BuildHostCheckStep(id: "login", title: "Sign in with the key", ok: false, detail: why)) }
            return steps
        }
        steps.append(BuildHostCheckStep(id: "reach", title: "Reach \(host.address)", ok: true))
        steps.append(BuildHostCheckStep(id: "login", title: "Sign in with the key", ok: true))
        let h = await service.health(of: host, maxAge: 0, withMirror: true)
        guard h.reachable else {
            steps.append(BuildHostCheckStep(id: "shell", title: "Run commands", ok: false, detail: h.error))
            return steps
        }
        let os = HostOS(rawValue: h.os ?? "") ?? .mac
        host.os = h.os
        steps.append(BuildHostCheckStep(id: "shell", title: "Run commands", ok: true,
                                        detail: [os.displayName, h.osVersion, os == .windows ? "PowerShell" : nil].compactMap { $0 }.joined(separator: ", ")))
        let tools = (h.tools ?? [:]).filter { $0.key != "shell" }.sorted { $0.key < $1.key }
        steps.append(BuildHostCheckStep(id: "tools", title: "Build tools", ok: !tools.isEmpty,
                                        detail: tools.isEmpty ? "None found (Xcode, Swift, cargo, .NET, MSVC, Gradle, Node, Docker, Go)"
                                            : tools.map { $0.value == "found" ? $0.key : "\($0.key) \($0.value)" }.joined(separator: ", ")))
        let free = h.freeDiskBytes
        steps.append(BuildHostCheckStep(id: "disk", title: "Disk space", ok: (free ?? .max) >= 5 * 1_073_741_824,
                                        detail: free.map { "\($0 / 1_073_741_824) GB free" } ?? "unknown"))
        let inv = HostScripts.invocation(os, .prepare, [host.resolvedRemoteRoot, ".joiner-test"])
        if let argv = try? transport.shellArgv(host, commandLine: inv.commandLine),
           let r = try? await RemoteCommand.run(argv, input: HostScripts.input(inv, body: .none), timeout: .seconds(30)) {
            let ok = r.exitCode == 0
            steps.append(BuildHostCheckStep(id: "folder", title: "Mirror folder \(host.resolvedRemoteRoot)", ok: ok,
                                            detail: ok ? nil : String(r.stderrText.suffix(200))))
        } else {
            steps.append(BuildHostCheckStep(id: "folder", title: "Mirror folder \(host.resolvedRemoteRoot)", ok: false, detail: "Couldn't run the check."))
        }
        return steps
    }

    // MARK: Cleanup

    public func cleanMirrors(name: String) async throws -> String {
        guard let host = BuildHostsFile.load(from: service.fileURL).host(named: name) else { throw BuildHostError("No build computer named \(name).") }
        let h = await service.health(of: host, maxAge: 0)
        guard h.reachable else { throw BuildHostError("\(name) can't be reached: \(h.error ?? "unknown error").") }
        if let busy = h.busyWith { throw BuildHostError("\(name) is running \"\(busy)\"; clean up after it finishes.") }
        let os = HostOS(rawValue: h.os ?? host.os ?? "") ?? .mac
        let inv = HostScripts.invocation(os, .clean, [host.resolvedRemoteRoot])
        let argv = try service.transport.shellArgv(host, commandLine: inv.commandLine)
        let r = try await RemoteCommand.run(argv, input: HostScripts.input(inv, body: .none), timeout: .seconds(300))
        guard r.exitCode == 0 else { throw BuildHostError("Cleaning \(name) failed: " + String(r.stderrText.suffix(300))) }
        let freed = UInt64(r.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).last ?? "") ?? 0
        _ = await service.health(of: host, maxAge: 0, withMirror: true)
        return "Freed \(BuildHostService.sizeText(freed)) on \(name)."
    }
}
