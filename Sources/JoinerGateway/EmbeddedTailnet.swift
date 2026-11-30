import Foundation
import Darwin
import CTailscale
import JoinerProtocol
import JoinerRemoteKit

/// libtailscale (Tailscale's userspace node) linked into the daemon. It lives in
/// `<directory>/tailscale` (0700), signs in once through the LocalAPI notification bus, and listens
/// on the tailnet for paired phones. Event driven: one thread brings the node up, a bus stream
/// reports state, and a dispatch source wakes for each accepted connection.
public final class EmbeddedTailnet: TailnetNode, @unchecked Sendable {
    private let directory: URL
    private let hostname: String
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()
    private var started = false
    private var node: Int32 = -1
    private var current = RemoteNetworkStatus(state: .starting)
    private var tracker = TailnetParsing.Tracker()
    private var onStatus: (@Sendable (RemoteNetworkStatus) -> Void)?
    private var onConnection: (@Sendable (any ByteStream) -> Void)?
    private var port: UInt16 = 7651
    private var bus: URLSession?
    private var acceptSource: DispatchSourceRead?
    private var session: BusSession?
    /// The Tailscale user this node is signed in as; connections from other users' devices are refused.
    private var ownerUserID: Int64?
    private let queue = DispatchQueue(label: "joiner.gateway.tailnet")

    public init(directory: URL, hostname: String = "joinercode-mac", log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.directory = directory; self.hostname = hostname; self.log = log
    }

    public var status: RemoteNetworkStatus { lock.withLock { current } }

    /// Environment variable listing the Go settings joinerd's launcher added (comma separated).
    public static let goTunedKey = "JOINER_GO_TUNED"

    /// joinerd's launcher (the app or its LaunchAgent) caps the Go runtime inside libtailscale with
    /// GOMAXPROCS and GOMEMLIMIT and lists what it set in `goTunedKey`. Go reads them once, while it
    /// initializes on its own thread at load time. This waits for that (any exported call blocks until
    /// the runtime is up; this one just reports an unknown node), then removes them from the
    /// daemon's environment so agents and tools it starts never inherit them. Call before spawning
    /// anything.
    public static func releaseGoTuning() {
        guard let list = ProcessInfo.processInfo.environment[goTunedKey] else { return }
        var buf = [CChar](repeating: 0, count: 8)
        _ = tailscale_errmsg(-1, &buf, buf.count)
        for name in list.split(separator: ",") where name.hasPrefix("GO") { unsetenv(String(name)) }
        unsetenv(goTunedKey)
    }

    public func start(port: UInt16, onStatus: @escaping @Sendable (RemoteNetworkStatus) -> Void,
                      onConnection: @escaping @Sendable (any ByteStream) -> Void) {
        let go = lock.withLock { () -> Bool in
            if started { return false }
            started = true
            self.port = port; self.onStatus = onStatus; self.onConnection = onConnection
            return true
        }
        guard go else { return }
        Thread.detachNewThread { [self] in bringUp() }
    }

    public func stop() {
        let (sd, src, sess) = lock.withLock { () -> (Int32, DispatchSourceRead?, BusSession?) in
            let r = (node, acceptSource, session)
            started = false; node = -1; acceptSource = nil; session = nil
            return r
        }
        src?.cancel()
        sess?.cancel()
        if sd >= 0 { _ = tailscale_close(sd) }
    }

    private func publish(_ s: RemoteNetworkStatus) {
        let changed = lock.withLock { () -> Bool in
            if current == s { return false }
            current = s
            return true
        }
        if changed { onStatus?(s) }
        if changed { log("remote: tailnet \(s.state.rawValue)") }
    }

    private func fail(_ message: String) {
        publish(RemoteNetworkStatus(state: .failed, message: message))
    }

    private func errorMessage(_ sd: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 512)
        _ = tailscale_errmsg(sd, &buf, buf.count)
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    // MARK: Bring-up (own thread)

    private func bringUp() {
        let dir = directory.appending(path: "tailscale")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { fail("Could not create the Tailscale state folder."); return }
        let sd = tailscale_new()
        guard sd >= 0 else { fail("Could not create the Tailscale node."); return }
        guard dir.path.withCString({ tailscale_set_dir(sd, $0) }) == 0,
              hostname.withCString({ tailscale_set_hostname(sd, $0) }) == 0,
              tailscale_set_ephemeral(sd, 0) == 0,
              tailscale_set_logfd(sd, -1) == 0 else { fail("Could not configure the Tailscale node."); return }
        let alive = lock.withLock { () -> Bool in
            if started { node = sd }
            return started
        }
        guard alive else { _ = tailscale_close(sd); return }
        guard tailscale_start(sd) == 0 else { fail("The Tailscale node failed to start."); return }

        var addr = [CChar](repeating: 0, count: 128)
        var proxyCred = [CChar](repeating: 0, count: 33)
        var apiCred = [CChar](repeating: 0, count: 33)
        guard tailscale_loopback(sd, &addr, addr.count, &proxyCred, &apiCred) == 0 else {
            fail("Could not reach the Tailscale node."); return
        }
        let host = String(decoding: addr.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let cred = String(decoding: apiCred.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let sess = BusSession(host: host, credential: cred) { [weak self] event in self?.handleBus(event) }
        lock.withLock { session = sess }
        sess.start()

        // Blocks until the node is signed in and running (or the node is closed).
        let rc = tailscale_up(sd)
        guard rc == 0 else {
            if lock.withLock({ started }) { fail("Tailscale did not come up.") }
            return
        }
        listen(sd)
    }

    private func listen(_ sd: Int32) {
        var listener: Int32 = 0
        let rc = "tcp".withCString { n in ":\(port)".withCString { a in tailscale_listen(sd, n, a, &listener) } }
        guard rc == 0 else { fail("Could not listen on the tailnet: \(errorMessage(sd))"); return }
        let src = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptReady(sd: sd, listener: listener) }
        lock.withLock { acceptSource = src }
        src.resume()
        refreshRunning(sd)
    }

    private func acceptReady(sd: Int32, listener: Int32) {
        var conn: Int32 = 0
        guard tailscale_accept(listener, &conn) == 0 else { return }
        var buf = [CChar](repeating: 0, count: 128)
        guard tailscale_getremoteaddr(listener, conn, &buf, buf.count) == 0 else { Darwin.close(conn); return }
        let addr = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let (owner, sess) = lock.withLock { (ownerUserID, session) }
        guard let sess else { Darwin.close(conn); return }
        let fd = conn
        // Ask the node who is calling before handing the connection to the gateway.
        sess.whois(addr) { [weak self] json in
            let peer = json.flatMap(TailnetParsing.whoisUserID)
            guard TailnetParsing.admits(peer: peer, owner: owner) else {
                self?.log("remote: refused a tailnet connection from a device outside this Tailscale account")
                Darwin.close(fd)
                return
            }
            self?.onConnection?(FileDescriptorStream(fileDescriptor: fd, remoteHost: Self.stripPort(addr)))
        }
    }

    static func stripPort(_ addr: String) -> String {
        if addr.hasPrefix("["), let end = addr.firstIndex(of: "]") { return String(addr[addr.index(after: addr.startIndex)..<end]) }
        if addr.filter({ $0 == ":" }).count == 1, let i = addr.lastIndex(of: ":") { return String(addr[..<i]) }
        return addr
    }

    // MARK: State

    private func handleBus(_ event: TailnetParsing.BusEvent) {
        let (sd, becameLogin, running) = lock.withLock { () -> (Int32, Bool, Bool) in
            let before = tracker.state
            tracker.apply(event)
            return (node, tracker.state == 2 && before != 2, tracker.state == 6)
        }
        if becameLogin { session?.requestLogin() }
        if running, sd >= 0 { queue.async { [weak self] in self?.refreshRunning(sd) } }
        else { publish(lock.withLock { tracker.status }) }
    }

    /// Reads the node's own name and addresses once it is running.
    private func refreshRunning(_ sd: Int32) {
        var json: UnsafeMutablePointer<CChar>?
        var info: (dnsName: String?, addresses: [String]) = (nil, [])
        var owner: Int64?
        if tailscale_status_json(sd, &json) == 0, let json {
            let data = Data(bytes: json, count: strlen(json))
            info = TailnetParsing.selfInfo(data)
            owner = TailnetParsing.selfUserID(data)
            free(json)
        }
        if info.addresses.isEmpty {
            var buf = [CChar](repeating: 0, count: 128)
            if tailscale_getips(sd, &buf, buf.count) == 0 {
                let s = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                info.addresses = s.split(separator: ",").map(String.init).filter { !$0.isEmpty && $0 != "invalid IP" }
            }
        }
        let status = lock.withLock { () -> RemoteNetworkStatus in
            if let owner { ownerUserID = owner }
            tracker.dnsName = info.dnsName
            tracker.addresses = info.addresses
            if tracker.state == nil, !info.addresses.isEmpty { tracker.state = 6 }
            return tracker.status
        }
        publish(status)
    }
}

/// Streams the LocalAPI notification bus and posts the sign-in request. The credential never leaves
/// this object and is never logged.
final class BusSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let host: String
    private let credential: String
    private let handler: @Sendable (TailnetParsing.BusEvent) -> Void
    private var session: URLSession?
    private var buffer = Data()
    private var loginRequested = false
    private var cancelled = false
    private var restarts = 0
    private let queue = DispatchQueue(label: "joiner.gateway.tailnet.bus")

    init(host: String, credential: String, handler: @escaping @Sendable (TailnetParsing.BusEvent) -> Void) {
        self.host = host; self.credential = credential; self.handler = handler
    }

    private func request(_ path: String, method: String) -> URLRequest? {
        guard let url = URL(string: "http://\(host)\(path)") else { return nil }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.timeoutInterval = 24 * 3600 * 365
        r.setValue("Basic " + Data(":\(credential)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        r.setValue("localapi", forHTTPHeaderField: "Sec-Tailscale")
        return r
    }

    func start() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 24 * 3600 * 365
        cfg.timeoutIntervalForResource = 24 * 3600 * 365
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        session = s
        watch()
    }

    private func watch() {
        guard let s = session, let r = request("/localapi/v0/watch-ipn-bus?mask=18", method: "GET") else { return }
        buffer = Data()
        // NotifyInitialState (2) so the current state arrives at once; no private keys (16).
        s.dataTask(with: r).resume()
    }

    func cancel() {
        queue.sync { cancelled = true }
        session?.invalidateAndCancel(); session = nil
    }

    /// The notification stream ended (the node restarted, or the loopback connection dropped). Without
    /// it the daemon would stop learning about sign-in and key expiry, so reopen it with a growing delay.
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task.originalRequest?.httpMethod == "GET" else { return }
        queue.async { [self] in
            guard !cancelled else { return }
            restarts += 1
            let delay = min(30.0, 1.0 * pow(2, Double(min(restarts - 1, 5))))
            queue.asyncAfter(deadline: .now() + delay * Double.random(in: 0.5...1)) { [self] in
                guard !cancelled else { return }
                watch()
            }
        }
    }

    /// Who a tailnet address belongs to (LocalAPI `whois`), as raw JSON. Its own session without a
    /// delegate, so the answer never reaches the bus stream's handlers.
    private lazy var lookups = URLSession(configuration: .ephemeral)

    func whois(_ addr: String, completion: @escaping @Sendable (Data?) -> Void) {
        let q = addr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? addr
        guard var r = request("/localapi/v0/whois?addr=\(q)", method: "GET") else { completion(nil); return }
        r.timeoutInterval = 5
        let s = queue.sync { lookups }
        s.dataTask(with: r) { data, response, _ in
            completion((response as? HTTPURLResponse)?.statusCode == 200 ? data : nil)
        }.resume()
    }

    func requestLogin() {
        guard let s = session, let r = request("/localapi/v0/login-interactive", method: "POST") else { return }
        s.dataTask(with: r).resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // The login POST answers with an empty body; only the watch stream carries lines.
        guard dataTask.originalRequest?.httpMethod == "GET" else { return }
        queue.async { [self] in restarts = 0 }
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer = Data(buffer[buffer.index(after: nl)...])
            if let e = TailnetParsing.busEvent(Data(line)) { handler(e) }
        }
    }
}
