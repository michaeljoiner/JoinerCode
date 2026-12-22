import Foundation
import JoinerProtocol

/// One agent sent to another computer. The one here stays, stopped, until its owner is happy with the move.
public struct AgentMove: Codable, Sendable, Identifiable, Equatable {
    public enum State: String, Codable, Sendable { case sent, confirmed, cancelled }
    public var id: String
    public var sessionID: SessionID
    public var title: String
    public var host: String
    /// Folder under `~/JoinerMoved` there.
    public var name: String
    /// Absolute path of the agent's working folder there.
    public var cwd: String
    public var conversationID: String
    public var state: State
    public var at: Date
}

/// Moves agents and keeps the list of moves (`<support>/agent-moves.json`).
public actor AgentMoves {
    /// What the daemon knows about the agent.
    public struct Source: Sendable {
        public var sessionID: SessionID
        public var title: String
        public var cwd: String
        public var conversationID: String
        public var transcript: URL
        public init(sessionID: SessionID, title: String, cwd: String, conversationID: String, transcript: URL) {
            self.sessionID = sessionID; self.title = title; self.cwd = cwd
            self.conversationID = conversationID; self.transcript = transcript
        }
    }
    public struct Outcome: Sendable { public var move: AgentMove; public var work: MovePack.Work }

    public nonisolated let service: BuildHostService
    private let file: URL
    private var busy: Set<SessionID> = []

    public init(service: BuildHostService) {
        self.service = service
        file = service.supportRoot.appending(path: "agent-moves.json")
    }

    public func all() -> [AgentMove] {
        guard let d = try? Data(contentsOf: file) else { return [] }
        return (try? JoinerWire.decoder.decode([AgentMove].self, from: d)) ?? []
    }
    private func save(_ m: AgentMove) throws {
        var l = all().filter { $0.id != m.id }
        l.append(m)
        try JoinerWire.encoder.encode(Array(l.suffix(100))).write(to: file, options: .atomic)
    }
    public func find(_ id: String) throws -> AgentMove {
        guard let m = all().first(where: { $0.id == id }) else { throw BuildHostError("No move \(id). See joiner remote moves.") }
        return m
    }

    private nonisolated func host(_ name: String) throws -> BuildHost {
        guard let h = service.hosts().first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw BuildHostError("No build computer named \(name).")
        }
        guard HostOS(h).isPOSIX else { throw BuildHostError("Agents can be moved to a Mac or Linux computer, not to a Windows PC yet.") }
        return h
    }
    private nonisolated func call(_ h: BuildHost, _ role: HostRole, _ args: [String], input: RemoteCommand.Input = .none,
                                  timeout: Duration) async throws -> String {
        if ShellQuote.unsendable(args) != nil { throw BuildHostError("A path contains a NUL character.") }
        let inv = HostScripts.invocation(HostOS(h), role, [h.resolvedRemoteRoot] + args)
        let r = try await RemoteCommand.run(try service.transport.shellArgv(h, commandLine: inv.commandLine), input: input, timeout: timeout)
        try Task.checkCancellation()
        guard r.exitCode == 0 else { throw BuildHostError("\(h.name): \(RemoteSims.said(r))") }
        return r.stdoutText
    }

    /// Checks the other computer, calls `stop` (the agent must not write while it is copied), then packs, sends
    /// and unpacks there. The agent's files here are only read. An error after `stop` leaves it stopped and whole.
    public func move(_ s: Source, to hostName: String, stop: @Sendable () async throws -> Void) async throws -> Outcome {
        guard UUID(uuidString: s.conversationID) != nil else { throw BuildHostError("This agent has no Claude conversation to move yet.") }
        guard FileManager.default.fileExists(atPath: s.transcript.path) else { throw BuildHostError("The conversation file \(s.transcript.path) was not found.") }
        guard busy.insert(s.sessionID).inserted else { throw BuildHostError("\(s.title) is already being moved.") }
        defer { busy.remove(s.sessionID) }
        let h = try host(hostName)

        func rev(_ what: String) async throws -> String? {
            let r = try await RemoteCommand.run(["/usr/bin/git", "-C", s.cwd, "rev-parse", what], timeout: .seconds(15))
            return r.exitCode == 0 ? r.stdoutText.trimmingCharacters(in: .newlines) : nil
        }
        guard let top = try await rev("--show-toplevel"), !top.isEmpty else { throw BuildHostError("\(s.cwd) is not in a git repository; a move needs one.") }
        // `a/b/` for a subfolder, empty at the root.
        let sub = (try await rev("--show-prefix") ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let root = URL(fileURLWithPath: top)
        if let why = ProjectMirror.refusal(root: root) { throw BuildHostError(why) }

        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let name = ProjectMirror.slug(for: root).split(separator: "-").dropLast().joined(separator: "-") + "-" + id
        var facts: [String: String] = [:]
        for l in try await call(h, .moveprep, [name], timeout: .seconds(45)).split(separator: "\n") {
            let kv = l.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count == 2 { facts[String(kv[0])] = String(kv[1]) }
        }
        guard let dest = facts["dest"], dest.hasPrefix("/") else { throw BuildHostError("\(h.name) gave no folder for the move.") }
        guard facts["git"]?.isEmpty == false else { throw BuildHostError("git is not installed on \(h.name).") }
        guard facts["claude"]?.isEmpty == false else {
            throw BuildHostError("Claude Code is not installed on \(h.name). Install it there and sign in, then move the agent.")
        }
        if let kb = facts["free"].flatMap(UInt64.init), kb < 5 << 20 { throw BuildHostError("\(h.name) has under 5 GB of free disk.") }
        let newCwd = sub.isEmpty ? dest : dest + "/" + sub

        try await stop()

        let work = FileManager.default.temporaryDirectory.appending(path: "joiner-move-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let packed = try await MovePack.bundle(project: root, into: work)
        // The conversation spells paths the way the agent saw them, which may go through a link.
        let seen = !sub.isEmpty && s.cwd.hasSuffix("/" + sub) ? String(s.cwd.dropLast(sub.count + 1)) : sub.isEmpty ? s.cwd : top
        try MovePack.conversation(transcript: s.transcript, id: s.conversationID, old: seen, new: dest, into: work)
        let tar = work.appending(path: "send.tar")
        let made = try await RemoteCommand.run(["/usr/bin/tar", "-cf", tar.path, "-C", work.path, "work.bundle", "session"], timeout: .seconds(600))
        guard made.exitCode == 0 else { throw BuildHostError("Packing the move failed: \(made.stderrText.suffix(300))") }
        let said = try await call(h, .movein, [name, id, packed.head ?? "-", packed.branch, packed.snapshot, packed.origin ?? "", s.conversationID,
                                               MovePack.claudeFolder(newCwd)],
                                  input: .scripted(prefix: Data(), body: .file(tar)), timeout: .seconds(1800))
        guard said.contains("JOINER-MOVED") else { throw BuildHostError("\(h.name) did not confirm the move.") }
        let m = AgentMove(id: id, sessionID: s.sessionID, title: s.title, host: h.name, name: name, cwd: newCwd,
                          conversationID: s.conversationID, state: .sent, at: Date())
        try save(m)
        return Outcome(move: m, work: packed)
    }

    /// The local command that opens the moved agent in a terminal: an interactive ssh running `claude --resume`.
    public nonisolated func resumeArgv(_ m: AgentMove) throws -> [String] {
        let h = try host(m.host)
        let inner = "cd " + ShellQuote.join([m.cwd]) + " && PATH=$PATH:$HOME/.local/bin && exec claude --resume " + ShellQuote.join([m.conversationID])
        let shell = HostOS(h) == .mac ? "/bin/zsh" : "/bin/bash"
        var argv = try service.transport.shellArgv(h, commandLine: ShellQuote.join([shell, "-lic", inner]))
        // Build calls run without a terminal; Claude Code needs one.
        if let i = argv.firstIndex(of: "-T") { argv[i] = "-tt" }
        return argv
    }

    /// The owner is happy with the agent there. The one here is kept: removing it is a separate choice.
    public func confirm(_ id: String) throws -> AgentMove {
        var m = try find(id)
        guard m.state != .cancelled else { throw BuildHostError("Move \(id) was cancelled.") }
        m.state = .confirmed
        try save(m)
        return m
    }

    /// Takes the copy back out, unless the agent has already worked there.
    public func cancel(_ id: String) async throws -> AgentMove {
        var m = try find(id)
        guard m.state == .sent else { throw BuildHostError("Move \(id) is already \(m.state.rawValue).") }
        _ = try await call(try host(m.host), .moveundo, [m.name, m.id, m.conversationID, MovePack.claudeFolder(m.cwd)], timeout: .seconds(120))
        m.state = .cancelled
        try save(m)
        return m
    }
}
