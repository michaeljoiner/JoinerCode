import Foundation
import JoinerProtocol

/// How JoinerCode reaches a build Mac. `SSHTransport` is the real one; `LoopbackTransport` runs everything
/// on this Mac in a folder, so the whole pipeline (lock, sync, run, pull) is tested without a network.
public protocol BuildHostTransport: Sendable {
    /// The local argv that runs `commandLine` on the host the way sshd does: one string, parsed by the
    /// host's login shell. `commandLine` comes from `RemoteScripts.commandLine`.
    func shellArgv(_ host: BuildHost, commandLine: String) throws -> [String]
    /// rsync options that reach the host, and the rsync spelling of an absolute path on it.
    func rsyncTarget(_ host: BuildHost, absolutePath: String) throws -> (options: [String], spec: String)
}

/// The system `ssh` and `rsync`, with an SSH config file JoinerCode writes per host. Nothing in
/// `~/.ssh/config` or `~/.ssh/known_hosts` is read or changed: host keys go to a JoinerCode-owned
/// known_hosts file (`StrictHostKeyChecking accept-new`), connections are shared through a ControlMaster
/// socket in a private folder, and `BatchMode` makes a missing key fail at once instead of prompting.
public struct SSHTransport: BuildHostTransport {
    /// `<supportRoot>/build-hosts/known_hosts` lives here.
    public let supportRoot: URL
    /// Private (0700) folder for the generated config files and ControlMaster sockets. Socket paths must
    /// stay under 104 bytes, so it's short and has no spaces: `/private/tmp/joinercode-<uid>`.
    public let runtimeDir: URL
    public let sshPath: String
    public let connectTimeout: Int
    public let localUser: String
    public let home: String

    public init(supportRoot: URL, runtimeDir: URL? = nil, sshPath: String = "/usr/bin/ssh", connectTimeout: Int = 5,
                localUser: String = NSUserName(), home: String = NSHomeDirectory()) {
        self.supportRoot = supportRoot
        self.runtimeDir = runtimeDir ?? URL(fileURLWithPath: "/private/tmp/joinercode-\(getuid())")
        self.sshPath = sshPath
        self.connectTimeout = connectTimeout
        self.localUser = localUser
        self.home = home
    }

    public var knownHostsURL: URL { supportRoot.appending(path: "build-hosts/known_hosts") }

    static func alias(_ host: BuildHost) -> String { "jc-" + host.name }

    func configURL(_ host: BuildHost) -> URL { runtimeDir.appending(path: "ssh-\(host.name).conf") }

    func expand(_ path: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + "/" + path.dropFirst(2) }
        return path
    }

    /// The config file's text. Values are validated (`BuildHost.validationProblem`) and paths quoted, so a
    /// host entry can't add directives of its own.
    public func configText(_ host: BuildHost) -> String {
        let user = host.user.flatMap { $0.isEmpty ? nil : $0 } ?? localUser
        var lines = [
            "# Written by JoinerCode for build Mac \"\(host.name)\". Rewritten on every use.",
            "Host \(Self.alias(host))",
            "  HostName \(host.hostname)",
            "  User \(user)",
        ]
        if let port = host.port { lines.append("  Port \(port)") }
        lines += [
            "  IdentityFile \"\(expand(host.resolvedKeyPath))\"",
            "  IdentitiesOnly yes",
            "  BatchMode yes",
            "  ConnectTimeout \(connectTimeout)",
            "  StrictHostKeyChecking accept-new",
            "  UserKnownHostsFile \"\(knownHostsURL.path)\"",
            "  GlobalKnownHostsFile /dev/null",
            "  ControlMaster auto",
            "  ControlPath \(runtimeDir.path)/cm-%C",
            "  ControlPersist 600",
            "  ServerAliveInterval 15",
            "  ServerAliveCountMax 4",
            "  ForwardAgent no",
            "  ForwardX11 no",
            "  ClearAllForwardings yes",
            "  RequestTTY no",
            "  LogLevel ERROR",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    /// Makes sure the private folder is ours and writes the host's config file. Returns its path.
    func prepare(_ host: BuildHost) throws -> String {
        if let problem = host.validationProblem { throw BuildHostError("Build Mac \(host.name): \(problem)") }
        // ssh binds `<ControlPath>.<16 random>` before renaming it, and a socket path stops at 104 bytes:
        // the folder gets 104 - "/cm-" - 40 (%C) - 17.
        guard !runtimeDir.path.contains(" "), runtimeDir.path.utf8.count <= 43 else {
            throw BuildHostError("The SSH socket folder \(runtimeDir.path) is too long or has a space.")
        }
        try Self.securePrivateDirectory(runtimeDir)
        try FileManager.default.createDirectory(at: knownHostsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let url = configURL(host)
        let text = configText(host)
        if (try? String(contentsOf: url, encoding: .utf8)) != text {
            try Data(text.utf8).write(to: url, options: .atomic)
            _ = chmod(url.path, 0o600)
        }
        return url.path
    }

    /// Creates `dir` mode 0700, or checks an existing one is a real folder this user owns that nobody else
    /// can open: a shared temp folder is open to other local users.
    public static func securePrivateDirectory(_ dir: URL) throws {
        let path = dir.path
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw BuildHostError("Could not create \(path): \(String(cString: strerror(errno)))")
        }
        var st = stat()
        guard lstat(path, &st) == 0 else { throw BuildHostError("Could not read \(path).") }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            throw BuildHostError("\(path) is not a folder owned by you; remove it and try again.")
        }
        if st.st_mode & 0o077 != 0, chmod(path, 0o700) != 0 {
            throw BuildHostError("\(path) is open to other users and couldn't be made private.")
        }
    }

    public func shellArgv(_ host: BuildHost, commandLine: String) throws -> [String] {
        let conf = try prepare(host)
        return [sshPath, "-F", conf, "-T", Self.alias(host), commandLine]
    }

    public func rsyncTarget(_ host: BuildHost, absolutePath: String) throws -> (options: [String], spec: String) {
        let conf = try prepare(host)
        guard ProjectMirror.isPlainRemotePath(absolutePath) else {
            throw BuildHostError("The folder on \(host.name) (\(absolutePath)) has characters rsync can't take; use a plain remote folder in Settings.")
        }
        // rsync splits -e on spaces; neither part has one (checked above).
        let remoteRsync = HostOS(host) == .mac ? "/usr/bin/rsync" : "rsync"
        return (["-e", "\(sshPath) -F \(conf) -T", "--rsync-path=\(remoteRsync)"], "\(Self.alias(host)):\(absolutePath)")
    }

    /// Ends the shared connection to `host` (after removing it, or to reconnect fresh).
    public func closeConnection(_ host: BuildHost) async {
        guard let conf = try? prepare(host) else { return }
        _ = try? await RemoteCommand.run([sshPath, "-F", conf, "-O", "exit", Self.alias(host)], timeout: .seconds(5))
    }
}

/// Runs the build-host pipeline on this Mac: the "remote" shell is `/bin/sh -c` (as sshd would run it with
/// a non-zsh login shell) and rsync copies between local folders. For tests, and for trying the scripts.
public struct LoopbackTransport: BuildHostTransport {
    public init() {}

    public func shellArgv(_ host: BuildHost, commandLine: String) throws -> [String] {
        ["/bin/sh", "-c", commandLine]
    }

    public func rsyncTarget(_ host: BuildHost, absolutePath: String) throws -> (options: [String], spec: String) {
        ([], absolutePath)
    }
}
