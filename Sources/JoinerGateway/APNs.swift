import Foundation
import CryptoKit
import JoinerProtocol
import JoinerRemoteKit

/// `apns.json` next to `AuthKey.p8` in the remote directory.
public struct APNsConfig: Codable, Sendable, Equatable {
    public var keyID: String
    public var teamID: String
    public var topic: String
    /// "development" or "production".
    public var environment: String

    public var host: String { environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com" }

    public static func load(directory: URL) -> APNsConfig? {
        guard let data = try? Data(contentsOf: directory.appending(path: "apns.json")),
              let c = try? JSONDecoder().decode(APNsConfig.self, from: data),
              !c.keyID.isEmpty, !c.teamID.isEmpty, !c.topic.isEmpty else { return nil }
        return c
    }

    /// True when both files exist. Only checks existence; the key itself is never read here.
    public static func filesPresent(directory: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: directory.appending(path: "apns.json").path)
            && fm.fileExists(atPath: directory.appending(path: "AuthKey.p8").path)
    }
}

/// Performs one HTTP/2 request to APNs. Returns the status code and body.
public typealias APNsSender = @Sendable (URLRequest) async throws -> (status: Int, body: Data)

enum APNsJWT {
    /// ES256 token: base64url(header).base64url(claims).base64url(r||s).
    static func make(keyPEM: String, keyID: String, teamID: String, issuedAt: Date) throws -> String {
        try make(key: P256.Signing.PrivateKey(pemRepresentation: keyPEM), keyID: keyID, teamID: teamID, issuedAt: issuedAt)
    }

    static func make(key: P256.Signing.PrivateKey, keyID: String, teamID: String, issuedAt: Date) throws -> String {
        let header = Data("{\"alg\":\"ES256\",\"kid\":\"\(keyID)\"}".utf8)
        let claims = Data("{\"iss\":\"\(teamID)\",\"iat\":\(Int(issuedAt.timeIntervalSince1970))}".utf8)
        let input = header.base64URLString + "." + claims.base64URLString
        let sig = try key.signature(for: Data(input.utf8))
        return input + "." + sig.rawRepresentation.base64URLString
    }
}

extension Data {
    var base64URLString: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Sends pushes to paired phones straight to APNs. Event driven: it only acts when the hub hands it an
/// event, and only holds a token for 50 minutes at a time.
actor PushNotifier {
    private let directory: URL
    private let send: APNsSender
    private let log: @Sendable (String) -> Void
    private let devices: @Sendable () async -> [StoredDevice]
    private let invalidToken: @Sendable (DeviceID) async -> Void
    /// This computer's id (`PairingCode.computerID` of the gateway's static key), sent in the clear as
    /// `"c"` so a phone paired with several computers picks the right push key.
    private let computerID: @Sendable () async -> String?

    private var config: APNsConfig?
    /// The parsed AuthKey.p8, kept until either file changes on disk.
    private var signingKey: P256.Signing.PrivateKey?
    private struct Stamp: Equatable { var config: Date?; var key: Date? }
    private var stamp: Stamp?
    private var jwt: (token: String, issued: Date)?

    /// Its own session: a 10 second request timeout (not URLSession.shared's 60), no waiting for
    /// connectivity, so a stuck APNs connection can't hold pushes back for a minute.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 30
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    /// Retries after a 429, a 5xx or a transport error; a 403 gets one immediate retry with a new token.
    static let maxRetries = 2

    private var sessions: [SessionID: Session] = [:]
    private var projects: [ProjectID: Project] = [:]
    private var attentions: [AttentionID: Attention] = [:]
    /// Proposals that are open and were pushed (or would have been), so the push can be taken back
    /// once one is answered anywhere.
    private var openProposals: Set<ProposalID> = []
    /// Each remote job's last phase, so a job that fails or finishes a long run pushes once.
    private var jobPhases: [String: RemoteJob.Phase] = [:]


    init(directory: URL, send: APNsSender?, log: @escaping @Sendable (String) -> Void,
         devices: @escaping @Sendable () async -> [StoredDevice], invalidToken: @escaping @Sendable (DeviceID) async -> Void,
         computerID: @escaping @Sendable () async -> String? = { nil }) {
        self.directory = directory; self.log = log; self.devices = devices; self.invalidToken = invalidToken
        self.computerID = computerID
        self.send = send ?? { request in
            let (data, response) = try await PushNotifier.session.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
    }

    /// True when APNs is configured. Files are read again only when their modification dates change,
    /// so a config written later is still picked up without reading and parsing on every push.
    func reload() -> Bool {
        let now = Stamp(config: Self.modified(directory.appending(path: "apns.json")),
                        key: Self.modified(directory.appending(path: "AuthKey.p8")))
        if now == stamp, config != nil, signingKey != nil { return true }
        if now != stamp { jwt = nil }
        stamp = now
        config = APNsConfig.load(directory: directory)
        signingKey = (try? String(contentsOf: directory.appending(path: "AuthKey.p8"), encoding: .utf8))
            .flatMap { try? P256.Signing.PrivateKey(pemRepresentation: $0) }
        if config == nil || signingKey == nil {
            logMissingOncePerDay()
            return false
        }
        return true
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// The daemon restarts often, so the last time this was logged is kept in a marker file's date.
    private func logMissingOncePerDay() {
        let marker = directory.appending(path: ".apns-missing-logged")
        let fm = FileManager.default
        if let at = (try? fm.attributesOfItem(atPath: marker.path)[.modificationDate]) as? Date,
           Date().timeIntervalSince(at) < 24 * 3600 { return }
        log("push: APNs is not configured (apns.json and AuthKey.p8), pushes are skipped")
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: marker.path) { fm.createFile(atPath: marker.path, contents: nil) }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: marker.path)
    }

    func handle(_ event: ServerEvent) async {
        switch event {
        case .snapshot(let s):
            sessions = Dictionary(s.sessions.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            projects = Dictionary(s.projects.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            attentions = Dictionary(s.attention.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            // Known, not news: a snapshot never pushes a proposal, it only remembers which are open.
            openProposals = Set((s.proposals ?? []).filter { Self.pushesProposal($0) }.map(\.id))
            // Jobs in a snapshot are known, not news (an older daemon sends none: keep what we had).
            if let jobs = s.remoteJobs { jobPhases = Dictionary(jobs.map { ($0.id, $0.phase) }, uniquingKeysWith: { $1 }) }
        case .remoteJobUpserted(let job):
            let before = jobPhases[job.id]
            jobPhases[job.id] = job.phase
            if jobPhases.count > 500 { jobPhases = jobPhases.filter { !$0.value.isFinished || $0.key == job.id } }
            if before?.isFinished != true { await pushRemoteJob(job) }
        case .projectUpserted(let p):
            projects[p.id] = p
        case .sessionRemoved(let id):
            sessions[id] = nil
        case .sessionUpserted(let s):
            let before = sessions[s.id]
            sessions[s.id] = s
            if let before, before.state != s.state {
                if s.state == .done { await pushFinished(s, category: "DONE") }
                else if s.state == .error { await pushFinished(s, category: "ERROR") }
            }
        case .attentionRaised(let a):
            let before = attentions[a.id]
            attentions[a.id] = a
            guard a.kind == .permission || a.kind == .question else { return }
            // One alert per request. A later version (a question's next part) only replaces the text.
            if before == nil { await pushAttention(a, alerts: true) }
            else if before?.version != a.version { await pushAttention(a, alerts: false) }
        case .attentionResolved(let id, _):
            guard let a = attentions.removeValue(forKey: id), a.kind == .permission || a.kind == .question else { return }
            await pushRemoval(id: a.id)
        case .proposalUpserted(let p):
            let wasOpen = openProposals.contains(p.id)
            if Self.pushesProposal(p) {
                openProposals.insert(p.id)
                if !wasOpen { await pushProposal(p) }
            } else if wasOpen {
                openProposals.remove(p.id)
                await pushRemoval(id: p.id)
            }
        case .proposalRemoved(let id):
            if openProposals.remove(id) != nil { await pushRemoval(id: id) }
        default:
            break
        }
    }

    // MARK: Building pushes

    private func projectName(for sessionID: SessionID) -> (name: String, id: String?) {
        guard let s = sessions[sessionID] else { return ("An agent", nil) }
        return (projects[s.projectID]?.name ?? s.displayTitle, s.projectID)
    }

    /// What a request's push says: what the agent wants in its own words, why, then the exact command. The
    /// agent wrote the first line, so the command is always there with it.
    static func attentionBody(_ a: Attention) -> String {
        // A permission's detail is the command; a question's detail is notes on its options.
        guard a.kind == .permission else { return a.title }
        let r = a.request
        let said = [r?.summary, r?.reason].map { $0.flatMap { $0.isEmpty ? nil : clip($0, bytes: 400) } }
        // Nothing in the agent's words: the command alone.
        guard said.contains(where: { $0 != nil }) else { return clip(a.detail ?? a.title, bytes: 1600) }
        let what = r?.command ?? r?.path ?? r?.url ?? a.detail
        let lines = [said[0] ?? a.title, said[1], what.map { clip($0, bytes: 1200) }]
        return lines.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// `text` cut to `bytes` of UTF-8, whole characters only: a push over 4 KB is refused by APNs.
    static func clip(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var out = "", used = 0
        for c in text {
            used += c.utf8.count
            if used > bytes - 3 { break }
            out.append(c)
        }
        return out + "…"
    }

    private func pushAttention(_ a: Attention, alerts: Bool) async {
        let (name, pid) = projectName(for: a.sessionID)
        let category = a.kind == .permission ? "ATTENTION_PERMISSION" : "ATTENTION_QUESTION"
        // Allow and Deny buttons answer with exactly these options; nil means no such button.
        let content = PushContent(title: "\(name) needs you", body: Self.attentionBody(a), threadID: pid, category: category,
                                  attentionID: a.id, attentionVersion: a.version, sessionID: a.sessionID, risk: a.risk,
                                  options: a.options.map { .init(id: $0.id, label: $0.label) }, acceptsText: a.acceptsText,
                                  allowOptionID: a.allowOption?.id, denyOptionID: a.denyOption?.id)
        await deliver(content, level: alerts ? "time-sensitive" : "passive", priority: alerts ? 10 : 5, collapseID: a.id, ttl: 3600)
    }

    private func pushFinished(_ s: Session, category: String) async {
        let name = projects[s.projectID]?.name ?? s.displayTitle
        let done = category == "DONE"
        let content = PushContent(title: done ? "\(name) finished" : "\(name) hit an error",
                                  body: s.lastMessage ?? s.displayTitle, threadID: s.projectID, category: category, sessionID: s.id)
        await deliver(content, level: "active", priority: 5, collapseID: String("s-\(s.id)".prefix(64)), ttl: 3600)
    }

    /// A remote job that failed or timed out, or one that succeeded after at least this long, pushes.
    static let longRemoteJobSeconds: TimeInterval = 300

    /// The push for a job that just finished, or nil when it says nothing (still running, cancelled, or a
    /// quick success). Same rules and words as the Mac's Builds page and the phones' own notices; the
    /// collapse id `remote-job-<id>` matches the phones' local notice so the two replace each other.
    static func remoteJobContent(_ j: RemoteJob, projectName: String?, agentName: String?) -> PushContent? {
        let place = [projectName, agentName ?? j.sessionTitle].compactMap { $0 }.joined(separator: " · ")
        let lead = place.isEmpty ? "" : place + ": "
        let label = j.label.isEmpty ? j.command : j.label
        switch j.phase {
        case .failed, .timedOut:
            let head = j.phase == .timedOut ? "\(label) timed out" : "\(label) failed" + (j.exitCode.map { " (exit \($0))" } ?? "")
            let last = j.error ?? j.tail?.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }.map { String($0.prefix(160)) }
            return PushContent(title: "Build failed on \(j.host)", body: lead + [head, last].compactMap { $0 }.joined(separator: ": "),
                               threadID: j.projectID, category: "ERROR", sessionID: j.sessionID)
        case .succeeded:
            guard let ended = j.endedAt else { return nil }
            let took = ended.timeIntervalSince(j.startedAt ?? j.queuedAt)
            guard took >= longRemoteJobSeconds else { return nil }
            return PushContent(title: "Build finished on \(j.host)", body: lead + "\(label) succeeded after \(duration(took))",
                               threadID: j.projectID, category: "DONE", sessionID: j.sessionID)
        case .queued, .syncing, .running, .pulling, .cancelled:
            return nil
        }
    }

    /// "45s", "2m 14s", "1h 4m".
    static func duration(_ seconds: TimeInterval) -> String {
        let n = max(0, Int(seconds.rounded()))
        if n < 60 { return "\(n)s" }
        if n < 3600 { return n % 60 == 0 ? "\(n / 60)m" : "\(n / 60)m \(n % 60)s" }
        return "\(n / 3600)h \(n % 3600 / 60)m"
    }

    static func remoteJobCollapseID(_ jobID: String) -> String { String("remote-job-\(jobID)".prefix(64)) }

    private func pushRemoteJob(_ j: RemoteJob) async {
        let project = j.projectID.flatMap { projects[$0]?.name }
        let agent = j.sessionID.flatMap { sessions[$0]?.title }
        guard let content = Self.remoteJobContent(j, projectName: project, agentName: agent) else { return }
        let failed = content.category == "ERROR"
        await deliver(content, level: failed ? "active" : "passive", priority: failed ? 10 : 5,
                      collapseID: Self.remoteJobCollapseID(j.id), ttl: 3600)
    }

    /// Proposals that wait on the owner's decision. Notices only report something, so they don't push.
    static func pushesProposal(_ p: Proposal) -> Bool {
        p.state == .open && p.kind != .notice
    }

    /// Starting agents or creating tasks can be approved from the lock screen; a PR to ship or an
    /// instruction file edit opens the app so the owner reads it first.
    static func proposalContent(_ p: Proposal, projectName: String, asker: String?) -> PushContent {
        let title: String
        var oneTap = false
        switch p.kind {
        case .idea:
            oneTap = true
            let n = p.spawn.count
            title = n == 0 ? "\(projectName): approve new work?"
                : n == 1 ? "\(projectName): start \(p.spawn[0].title)?"
                : "\(projectName): start \(n) agents?"
        case .ship: title = "\(projectName): ready to ship"
        case .instructionEdit: title = "\(projectName): edit \(p.path ?? "an instruction file")?"
        case .notice: title = projectName
        }
        var lines: [String] = []
        if let asker { lines.append("\(asker) asks: \(p.title)") } else { lines.append(p.title) }
        if let first = p.body.split(whereSeparator: \.isNewline).first {
            let t = first.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { lines.append(t.count > 160 ? String(t.prefix(159)) + "…" : t) }
        }
        return PushContent(title: title, body: lines.joined(separator: "\n"), threadID: p.projectID,
                           category: oneTap ? PushContent.proposalCategory : PushContent.proposalOpenCategory,
                           sessionID: p.sessionID, risk: oneTap ? .low : .high, proposalID: p.id)
    }

    private func pushProposal(_ p: Proposal) async {
        let name = projects[p.projectID]?.name ?? "A project"
        let asker = p.sessionID.flatMap { sessions[$0]?.title }
        await deliver(Self.proposalContent(p, projectName: name, asker: asker), level: "time-sensitive", priority: 10,
                      collapseID: p.id, ttl: 6 * 3600)
    }

    private func pushRemoval(id: String) async {
        guard reload() else { return }
        var body: [String: Any] = ["aps": ["content-available": 1], "r": id]
        if let c = await computerID() { body[RemotePush.computerIDKey] = c }
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return }
        let jobs = await devices().filter { $0.pushToken != nil }.map { ($0, payload) }
        await postAll(jobs, pushType: "background", priority: 5, collapseID: id, ttl: 3600)
    }

    /// Alert and background pushes to each device's notification token, all devices at once.
    private func postAll(_ jobs: [(StoredDevice, Data)], pushType: String, priority: Int, collapseID: String, ttl: Int) async {
        guard let config, !jobs.isEmpty else { return }
        let gone = await withTaskGroup(of: DeviceID?.self) { group -> [DeviceID] in
            for (device, payload) in jobs {
                guard let token = device.pushToken else { continue }
                let id = device.id, environment = device.pushEnvironment
                group.addTask {
                    let result = await self.post(token: token, environment: environment, device: id, body: payload, pushType: pushType,
                                                 topic: config.topic, priority: priority, collapseID: collapseID, ttl: ttl)
                    return result == .gone ? id : nil
                }
            }
            var out: [DeviceID] = []
            for await id in group { if let id { out.append(id) } }
            return out
        }
        for id in gone { await invalidToken(id) }
    }

    private func deliver(_ content: PushContent, level: String, priority: Int, collapseID: String, ttl: Int) async {
        guard reload() else { return }
        var jobs: [(StoredDevice, Data)] = []
        let computer = await computerID()
        for d in await devices() where d.pushToken != nil {
            guard let sealed = try? RemotePush.seal(content, pushKey: d.pushKey) else { continue }
            let body = RemotePush.alertPayload(sealed: sealed, computerID: computer, category: content.category, level: level)
            guard let payload = try? JSONSerialization.data(withJSONObject: body) else { continue }
            jobs.append((d, payload))
        }
        await postAll(jobs, pushType: "alert", priority: priority, collapseID: collapseID, ttl: ttl)
    }

    // MARK: HTTP

    private func token() throws -> String {
        guard let config, let signingKey else { throw RemoteError.notConnected }
        if let jwt, Date().timeIntervalSince(jwt.issued) < 50 * 60 { return jwt.token }
        let now = Date()
        let t = try APNsJWT.make(key: signingKey, keyID: config.keyID, teamID: config.teamID, issuedAt: now)
        jwt = (t, now)
        return t
    }

    enum PostResult: Equatable { case sent, failed, gone }

    private func post(token: String, environment: String?, device: DeviceID, body: Data, pushType: String, topic: String,
                      priority: Int, collapseID: String?, ttl: Int) async -> PostResult {
        guard let config else { return .failed }
        let host = (environment ?? config.environment) == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(token)") else { return .failed }
        var retries = 0
        var refreshedToken = false
        while true {
            guard let auth = try? self.token() else { return .failed }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("bearer \(auth)", forHTTPHeaderField: "authorization")
            req.setValue(topic, forHTTPHeaderField: "apns-topic")
            req.setValue(pushType, forHTTPHeaderField: "apns-push-type")
            req.setValue(String(priority), forHTTPHeaderField: "apns-priority")
            if let collapseID { req.setValue(collapseID, forHTTPHeaderField: "apns-collapse-id") }
            req.setValue(String(Int(Date().timeIntervalSince1970) + ttl), forHTTPHeaderField: "apns-expiration")
            do {
                let (status, data) = try await send(req)
                if status == 200 { log("push: \(pushType) priority \(priority) status 200"); return .sent }
                let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String ?? "?"
                log("push: \(pushType) priority \(priority) status \(status) \(reason) for device \(device.prefix(8))")
                if status == 403 {
                    jwt = nil
                    // Usually an expired or rotated provider token: one immediate try with a fresh one.
                    if !refreshedToken { refreshedToken = true; continue }
                    return .failed
                }
                if status == 410 || reason == "BadDeviceToken" || reason == "Unregistered" || reason == "DeviceTokenNotForTopic"
                    || reason == "ExpiredToken" {
                    return .gone
                }
                guard status == 429 || status >= 500 else { return .failed }
            } catch {
                log("push: \(pushType) priority \(priority) request failed: \(error.localizedDescription)")
            }
            guard retries < Self.maxRetries, !Task.isCancelled else { return .failed }
            retries += 1
            // 0.5 s then 1.5 s, with jitter. Other devices' sends run meanwhile.
            let base = retries == 1 ? 0.5 : 1.5
            try? await Task.sleep(for: .seconds(base * Double.random(in: 0.8...1.2)))
        }
    }
}
