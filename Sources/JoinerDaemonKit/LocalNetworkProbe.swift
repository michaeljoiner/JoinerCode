import Foundation
import Network
import JoinerProtocol

/// Detects the macOS Local Network permission block. When joinerd lacks it, connects to LAN addresses
/// fail at once with EHOSTUNREACH ("No route to host") although the router is fine. The probe connects
/// to the LAN default gateway: a refusal or a connection means the LAN is reachable, EHOSTUNREACH or
/// ENETUNREACH on a working Wi-Fi/Ethernet route means blocked, and a timeout proves nothing.
/// It runs when the network path changes and when an agent reports an unreachable host, never on a timer.
public enum LocalNetworkProbe {
    public enum Outcome: Equatable, Sendable { case reachable, blocked, inconclusive }

    /// `err` is the errno of a non-blocking connect once it finished (0 for success), or nil on timeout.
    public static func classify(connectError err: Int32?) -> Outcome {
        guard let err else { return .inconclusive }
        switch err {
        case 0, ECONNREFUSED, ECONNRESET: return .reachable
        case EHOSTUNREACH, ENETUNREACH: return .blocked
        default: return .inconclusive
        }
    }

    /// Combines the attempts on several ports: any answer from the router means reachable.
    public static func combine(_ outcomes: [Outcome]) -> Outcome {
        if outcomes.contains(.reachable) { return .reachable }
        if outcomes.contains(.blocked) { return .blocked }
        return .inconclusive
    }

    /// RFC 1918 (the ranges a home or office LAN uses).
    public static func isPrivate(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4, p.allSatisfy({ (0...255).contains($0) }) else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
    }

    /// Reads `gateway:` and `interface:` from `route -n get default` output. Only a private gateway on a
    /// physical interface (en*) counts: a VPN's tunnel gateway says nothing about the LAN.
    public static func parseGateway(routeOutput: String) -> String? {
        var gateway: String?, interface: String?
        for line in routeOutput.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("gateway:") { gateway = t.dropFirst(8).trimmingCharacters(in: .whitespaces) }
            if t.hasPrefix("interface:") { interface = t.dropFirst(10).trimmingCharacters(in: .whitespaces) }
        }
        guard let gateway, let interface, interface.hasPrefix("en"), isPrivate(gateway) else { return nil }
        return gateway
    }

    /// Blocking: runs `route` and up to three connects of 1.5 s each. Call from a utility queue.
    public static func run() -> Outcome {
        guard let out = routeOutput(), let gateway = parseGateway(routeOutput: out) else { return .inconclusive }
        return combine([80, 443, 53].map { classify(connectError: connect(gateway, port: $0, timeoutMs: 1500)) })
    }

    private static func routeOutput() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/route")
        p.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private static func connect(_ ip: String, port: UInt16, timeoutMs: Int32) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return nil }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r == 0 { return 0 }
        if errno != EINPROGRESS { return errno }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0 else { return nil }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err
    }
}

/// Collapses repeated `notify_user` cards: the same title (case, spacing and punctuation ignored) inside
/// the window is dropped.
struct NotifyDedupe {
    var window: TimeInterval = 600
    private var seen: [String: Date] = [:]

    static func normalize(_ title: String) -> String {
        title.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init).reduce(into: "") { $0.append($1) }
    }

    /// True when this one should be shown; records it.
    mutating func admit(_ title: String, now: Date = .now) -> Bool {
        seen = seen.filter { now.timeIntervalSince($0.value) < window }
        let key = Self.normalize(title)
        if seen[key] != nil { return false }
        seen[key] = now
        return true
    }
}

extension Daemon {
    /// Full Disk Access shows as being allowed to open the user's privacy database, which macOS keeps
    /// from every process without it. Cheap (one open), so it runs on each Mac app connect.
    static func currentAccess() -> DaemonAccess {
        let db = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
        let fd = open(db, O_RDONLY)
        let fda: Bool
        if fd >= 0 { close(fd); fda = true } else { fda = errno != EPERM && errno != EACCES }
        let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? CommandLine.arguments.first ?? "joinerd"
        return DaemonAccess(fullDiskAccess: fda, executablePath: exe)
    }

    /// Starts the path monitor. Its first callback is the startup check; later ones are network changes.
    func startLocalNetworkMonitor() {
        guard pathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied, let self else { return }
            self.queue.async { self.checkLocalNetwork(force: false) }
        }
        m.start(queue: DispatchQueue(label: "joiner.localnet", qos: .utility))
        pathMonitor = m
    }

    /// Probes in the background and tells clients when the answer changes. At most one probe a minute.
    func checkLocalNetwork(force: Bool) {
        let now = Date()
        if localNetworkProbing { return }
        if !force, let last = lastLocalNetworkProbe, now.timeIntervalSince(last) < 60 { return }
        localNetworkProbing = true
        lastLocalNetworkProbe = now
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = LocalNetworkProbe.run()
            guard let self else { return }
            self.queue.async { self.localNetworkProbed(outcome) }
        }
    }

    private func localNetworkProbed(_ outcome: LocalNetworkProbe.Outcome) {
        localNetworkProbing = false
        guard outcome != .inconclusive else { return }
        let blocked = outcome == .blocked
        guard blocked != (localNetwork?.blocked ?? false) else { return }
        let status = LocalNetworkStatus(blocked: blocked)
        localNetwork = status
        log(blocked ? "local network: blocked (connects to the LAN gateway fail with no route); needs the macOS Local Network permission"
                    : "local network: reachable again")
        for c in connections.values where c.subscribed && c.kind == .mac { send(c, .localNetwork(status)) }
    }

    /// True when text from an agent looks like a LAN connection failure (worth a probe).
    static func mentionsUnreachableHost(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["no route to host", "timed out", "timeout", "unreachable", "port 22", "connection refused"].contains { t.contains($0) }
    }
}
