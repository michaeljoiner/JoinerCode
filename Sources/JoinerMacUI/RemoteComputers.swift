import AppKit
import Darwin
import Foundation
import JoinerProtocol
import os
import SystemConfiguration

/// Another computer running JoinerCode that this app can show instead of its own (docs/remote-computers.md).
/// The app reaches its daemon over SSH: `ssh -L` forwards the other computer's `joinerd.sock` to a
/// socket file here, and the app and every `joiner attach` use that file instead of the local one.
struct RemoteComputer: Codable, Hashable, Identifiable, Sendable {
    /// Short and file-name safe: it names the folder that holds the forwarded socket.
    var id: String
    var name: String
    var hostname: String
    var user: String?
    var keyPath: String?
    var port: Int?

    static func makeID(for name: String, taken: Set<String>) -> String {
        var base = String(name.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(16))
        if base.isEmpty || base == "local" { base = "computer" }
        var id = base, n = 2
        while taken.contains(id) { id = base + String(n); n += 1 }
        return id
    }

    /// Nil when the fields are fine. A host or user starting with "-" would read as an ssh option.
    var problem: String? {
        let h = hostname.trimmingCharacters(in: .whitespaces)
        if h.isEmpty { return "Enter the computer's host name or address." }
        if h.hasPrefix("-") || h.contains(where: \.isWhitespace) { return "The host can't start with - or contain spaces." }
        if let u = user, u.hasPrefix("-") || u.contains(where: \.isWhitespace) { return "The user can't start with - or contain spaces." }
        return nil
    }
}

/// The saved computers, and which one this copy of the app shows.
enum RemoteComputers {
    static let listKey = "remoteComputers"
    /// The computer the app opens to: a `RemoteComputer.id`, or "local" (also when unset).
    static let shownKey = "computerShown"
    /// Set by "Open in New Window": this copy shows that computer whatever `shownKey` says.
    static let envKey = "JOINER_REMOTE"
    static let localID = "local"

    static func load() -> [RemoteComputer] {
        guard let data = UserDefaults.standard.data(forKey: listKey) else { return [] }
        return (try? JSONDecoder().decode([RemoteComputer].self, from: data)) ?? []
    }

    static func save(_ list: [RemoteComputer]) {
        if let data = try? JSONEncoder().encode(list) { UserDefaults.standard.set(data, forKey: listKey) }
    }

    /// Read once at launch. Nil: this Mac. A test daemon (`JOINER_SOCKET`) always means this Mac.
    static let current: RemoteComputer? = {
        let env = ProcessInfo.processInfo.environment
        if let s = env["JOINER_SOCKET"], !s.isEmpty { return nil }
        let id = env[envKey] ?? UserDefaults.standard.string(forKey: shownKey) ?? localID
        return load().first { $0.id == id }
    }()

    /// This copy was opened for one computer beside another copy ("Open in New Window").
    static var isExtraCopy: Bool { ProcessInfo.processInfo.environment[envKey] != nil }

    /// This Mac's name for the menu ("Mac mini").
    /// (SCDynamicStore: no DNS lookup, unlike Host.current().)
    static var localName: String { SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "This Mac" }
}

/// The daemon socket this copy of the app talks to. Nonisolated so socket code off the main actor can read it.
enum DaemonSocket {
    /// Set when the app talks to anything but this Mac's own daemon: a test daemon (`JOINER_SOCKET`, as
    /// perf.sh sets) or another computer's, forwarded over SSH.
    static let override: URL? = {
        if let s = ProcessInfo.processInfo.environment["JOINER_SOCKET"], !s.isEmpty { return URL(fileURLWithPath: s) }
        return RemoteComputers.current.map(RemoteLink.socketURL(for:))
    }()

    static var url: URL { override ?? JoinerWire.socketURL() }
}

/// Keeps the SSH forward to `computer` running for as long as the app runs. Reads the other daemon's
/// client token once per connect (the app's hello carries it), then holds `ssh -N -L` open and starts
/// it again when it drops, backing off while the computer can't be reached.
@MainActor
@Observable
final class RemoteLink {
    let computer: RemoteComputer
    /// Why the link is down (shown in the connection banner), or nil while it's up or starting.
    private(set) var problem: String?
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(computer: RemoteComputer) { self.computer = computer }

    nonisolated static let log = Logger(subsystem: "com.joinercode.mac", category: "remote")

    nonisolated static func folder(for c: RemoteComputer) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/JoinerCode/remote/\(c.id)")
    }

    nonisolated static func socketURL(for c: RemoteComputer) -> URL { folder(for: c).appending(path: "joinerd.sock") }

    func start() {
        guard task == nil else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        Self.log.notice("starting link to \(self.computer.hostname, privacy: .public)")
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel(); task = nil
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        try? FileManager.default.removeItem(at: Self.folder(for: computer).appending(path: "ssh.pid"))
    }

    private func run() async {
        let dir = Self.folder(for: computer)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Self.killStale(pidFile: dir.appending(path: "ssh.pid"))
        var backoff: Double = 1
        while !Task.isCancelled {
            let began = Date()
            switch await Self.readRemote(computer) {
            case .failure(let failure):
                Self.log.error("link to \(self.computer.hostname, privacy: .public): \(failure.message, privacy: .public)")
                problem = failure.message
            case .success(let home):
                let remoteSocket = home + "/Library/Application Support/JoinerCode/joinerd.sock"
                let (p, stderr) = Self.forward(computer, local: Self.socketURL(for: computer).path, remote: remoteSocket)
                do { try p.run() } catch { problem = "Couldn't start ssh: \(error.localizedDescription)"; break }
                process = p
                try? String(p.processIdentifier).write(to: dir.appending(path: "ssh.pid"), atomically: true, encoding: .utf8)
                problem = nil
                Self.log.notice("forwarding \(self.computer.hostname, privacy: .public) (ssh pid \(p.processIdentifier))")
                await Self.waitForExit(p)
                process = nil
                if Task.isCancelled { return }
                let said = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                problem = Self.explain(said, exitCode: p.terminationStatus, name: computer.name)
                Self.log.error("ssh to \(self.computer.hostname, privacy: .public) ended \(p.terminationStatus): \(said, privacy: .public)")
            }
            // A link that held for a while starts over quickly; one that keeps failing backs off.
            if Date().timeIntervalSince(began) > 30 { backoff = 1 }
            try? await Task.sleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 30)
        }
    }

    // MARK: ssh

    /// Options every ssh call to `c` shares. Never asks for a password: the app has no terminal to ask in.
    nonisolated static func sshOptions(_ c: RemoteComputer) -> [String] {
        var a = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new",
                 "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
        if let key = c.keyPath.map(expand), !key.isEmpty {
            a += ["-i", key, "-o", "IdentitiesOnly=yes"]
        } else {
            // The key JoinerCode makes for linked computers, then the usual ones. Naming any key turns
            // off ssh's own default list, so the defaults are named too.
            for name in [BuildHost.defaultKeyPath, "~/.ssh/id_ed25519", "~/.ssh/id_ecdsa", "~/.ssh/id_rsa"] {
                let key = expand(name)
                if FileManager.default.fileExists(atPath: key) { a += ["-i", key] }
            }
        }
        if let p = c.port { a += ["-p", String(p)] }
        if let u = c.user, !u.isEmpty { a += ["-l", u] }
        return a
    }

    nonisolated static func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }

    /// The other computer's home folder, after saving its daemon's client token next to the local socket.
    nonisolated static func readRemote(_ c: RemoteComputer) async -> Result<String, Failure> {
        let script = #"printf '%s\n' "$HOME"; cat "$HOME/Library/Application Support/JoinerCode/mac.token""#
        let r = await run(["/usr/bin/ssh"] + sshOptions(c) + [c.hostname, script], timeout: 20)
        let lines = r.out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard r.code == 0, lines.count >= 2, lines[0].hasPrefix("/"), !lines[1].isEmpty else {
            if r.code == 0 || r.err.contains("No such file") {
                return .failure(Failure("JoinerCode isn't running on \(c.name). Open it there once."))
            }
            log.error("ssh to \(c.hostname, privacy: .public) exited \(r.code): \(r.err, privacy: .public)")
            return .failure(Failure(explain(r.err, exitCode: r.code, name: c.name)))
        }
        let tokenURL = folder(for: c).appending(path: "mac.token")
        try? FileManager.default.removeItem(at: tokenURL)
        FileManager.default.createFile(atPath: tokenURL.path, contents: Data(lines[1].utf8), attributes: [.posixPermissions: 0o600])
        return .success(lines[0])
    }

    struct Failure: Error { let message: String; init(_ m: String) { message = m } }

    nonisolated static func forward(_ c: RemoteComputer, local: String, remote: String) -> (Process, Pipe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        // Not `-N`: the remote side reads stdin until it ends, and stdin is a pipe only this app holds.
        // However the app goes away (quit, crash, kill), the pipe closes and ssh follows it out.
        p.arguments = ["-T", "-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindUnlink=yes",
                       "-o", "StreamLocalBindMask=0177"] + sshOptions(c) + ["-L", local + ":" + remote, c.hostname, "cat >/dev/null"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        p.standardInput = Pipe()
        return (p, err)
    }

    /// ssh's complaint, in a line a person can act on.
    nonisolated static func explain(_ stderr: String, exitCode: Int32, name: String) -> String {
        let s = stderr.lowercased()
        if s.contains("permission denied") { return "\(name) didn't accept this Mac's key. Add it there (Add Computer shows how)." }
        if s.contains("could not resolve") { return "Can't find \(name) on the network." }
        if s.contains("connection refused") { return "\(name) refused SSH. Turn on Remote Login there (System Settings > General > Sharing)." }
        // macOS answers "No route to host" at once when it blocks the app (and the ssh it starts) from
        // the local network, which looks like a missing computer. Say what to allow.
        if s.contains("no route") { return localNetworkBlocked(name) }
        if s.contains("timed out") || s.contains("host is down") { return "Can't reach \(name)." }
        if s.contains("host key verification failed") || s.contains("remote host identification has changed") {
            return "\(name)'s SSH host key changed. Check it, then remove its line from ~/.ssh/known_hosts."
        }
        let last = stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return last.isEmpty ? "The link to \(name) closed (ssh exit \(exitCode))." : "\(name): \(last)"
    }

    nonisolated static let localNetworkHint = "allow JoinerCode under System Settings > Privacy & Security > Local Network"

    nonisolated static func localNetworkBlocked(_ name: String) -> String {
        "Can't reach \(name). If it's on, macOS may be keeping JoinerCode off the local network: \(localNetworkHint), then open JoinerCode again."
    }

    nonisolated static func run(_ argv: [String], timeout: Double) async -> (code: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "", error.localizedDescription) }
        let killer = Task { try? await Task.sleep(for: .seconds(timeout)); if p.isRunning { p.terminate() } }
        // Read both pipes before waiting, so a full pipe can't hold the process.
        async let o = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
        async let e = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
        let (od, ed) = await (o, e)
        await waitForExit(p)
        killer.cancel()
        return (p.terminationStatus, String(data: od, encoding: .utf8) ?? "", String(data: ed, encoding: .utf8) ?? "")
    }

    nonisolated static func waitForExit(_ p: Process) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async { p.waitUntilExit(); cont.resume() }
        }
    }

    /// An ssh left from a copy of the app that crashed still holds the socket; end it.
    nonisolated static func killStale(pidFile: URL) {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return }
        var name = [CChar](repeating: 0, count: 64)
        if proc_name(pid, &name, UInt32(name.count)) > 0, String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == "ssh" { kill(pid, SIGTERM) }
        try? FileManager.default.removeItem(at: pidFile)
    }
}

extension RemoteLink.Failure: CustomStringConvertible { var description: String { message } }

/// Switching the computer the app shows. The whole app follows one daemon, so switching starts a fresh
/// copy of the app on the other computer's socket and quits this one; the agents keep running on both.
@MainActor
enum ComputerSwitch {
    /// `nil` is this Mac.
    static func show(_ computer: RemoteComputer?) {
        let id = computer?.id ?? RemoteComputers.localID
        guard id != (RemoteComputers.current?.id ?? RemoteComputers.localID) || RemoteComputers.isExtraCopy else { return }
        UserDefaults.standard.set(id, forKey: RemoteComputers.shownKey)
        UserDefaults.standard.synchronize()
        launchCopy(environment: [:]) { NSApp.terminate(nil) }
    }

    /// Another copy of the app, beside this one, showing `computer`.
    static func openWindow(for computer: RemoteComputer?) {
        launchCopy(environment: [RemoteComputers.envKey: computer?.id ?? RemoteComputers.localID]) {}
    }

    private static func launchCopy(environment: [String: String], then done: @escaping @MainActor () -> Void) {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.environment = environment
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, error in
            Task { @MainActor in
                if let error {
                    let alert = NSAlert()
                    alert.messageText = "Couldn't open JoinerCode"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                    return
                }
                done()
            }
        }
    }
}
