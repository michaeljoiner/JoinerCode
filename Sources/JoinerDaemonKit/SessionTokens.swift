import Foundation
import CryptoKit
import JoinerProtocol

/// Per-session MCP tokens. A token is HMAC-SHA256(daemon key, session id): unguessable without the key,
/// stable across daemon restarts (the agent keeps the one it was launched with) and cheap to check, so
/// the daemon stores nothing per session. The key is 32 random bytes in `session-token.key` (mode 600)
/// next to the state file. The launcher hands each agent its token in `JOINER_SESSION_TOKEN` and in the
/// MCP bridge arguments (`joiner mcp --token`), and the bridge sends it in its hello.
public final class SessionTokens: Sendable {
    /// A `.callTool` for a session id needs that session's token. A token that is present but wrong is
    /// always refused. Agents started before `enforcedSince` (by an older daemon, whose launches may
    /// not have set `JOINER_SESSION_TOKEN` for `joiner heavy`) are grandfathered when they send none,
    /// so turning this on can't cut off an agent that is running. Every launch since passes `--token`
    /// and `JOINER_SESSION_TOKEN`.
    public static let enforce = true

    /// The Mac app presents `macToken` in its hello. While false, a `.mac` client without one is still
    /// trusted (an app from before this release talking to a new daemon) and the daemon logs it once.
    /// Flip to true in the next release, when app and daemon always ship together. A wrong token is
    /// refused either way.
    public static let enforceMac = false

    /// A session older than the cutoff may call without a token. Unknown sessions never may.
    static func grandfathered(startedAt: Date?, cutoff: Date) -> Bool {
        guard let startedAt else { return false }
        return startedAt < cutoff
    }

    private let key: SymmetricKey
    /// When the first enforcing daemon started (`session-token.since`, written once): the agents
    /// already running then were launched by a daemon that may not have handed them every token.
    public let enforcedSince: Date

    public init(keyURL: URL) {
        let fm = FileManager.default
        let sinceURL = keyURL.deletingLastPathComponent().appending(path: "session-token.since")
        if let text = try? String(contentsOf: sinceURL, encoding: .utf8),
           let t = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            enforcedSince = Date(timeIntervalSince1970: t)
        } else {
            // Whole seconds, rounded down, so the file and this value are the same date.
            let seconds = Int(Date().timeIntervalSince1970)
            try? fm.createDirectory(at: sinceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? String(seconds).write(to: sinceURL, atomically: true, encoding: .utf8)
            enforcedSince = Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        if let data = try? Data(contentsOf: keyURL), data.count == 32 {
            key = SymmetricKey(data: data)
        } else {
            let fresh = SymmetricKey(size: .bits256)
            let data = fresh.withUnsafeBytes { Data($0) }
            try? fm.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? data.write(to: keyURL, options: .atomic)) != nil {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            }
            key = fresh
        }
        // The Mac app reads this to prove it is the app (same user only; the file is mode 600).
        let macURL = keyURL.deletingLastPathComponent().appending(path: "mac.token")
        let tokenText = Data(Self.macTokenHex(key: key).utf8)
        if (try? Data(contentsOf: macURL)) != tokenText, (try? tokenText.write(to: macURL, options: .atomic)) != nil {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: macURL.path)
        }
    }

    private static func macTokenHex(key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data("client:mac".utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    public func isValidMacToken(_ token: String) -> Bool {
        guard let given = Self.bytes(hex: token) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: Data("client:mac".utf8), using: key)
    }

    public func token(for sessionID: SessionID) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(sessionID.utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    public func isValid(_ token: String, for sessionID: SessionID) -> Bool {
        guard let given = Self.bytes(hex: token) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: Data(sessionID.utf8), using: key)
    }

    static func bytes(hex: String) -> Data? {
        guard hex.count % 2 == 0, hex.count <= 128 else { return nil }
        var out = Data(); var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b); i = j
        }
        return out
    }
}

extension Daemon {
    /// Tools only the Mac app may call: saving App Store credentials, and telling the daemon which
    /// device window is on screen.
    static let appOnlyTools: Set<String> = ["store_credentials", "device_viewing", "device_hold"]

    /// Nil when the call may go ahead, else the refusal. The Mac app is exempt when it proves itself with
    /// its token (or, until `enforceMac`, when it sends none). A call without a session id is otherwise
    /// taken only from a local CLI connection that isn't an agent's bridge; everything else needs the
    /// token of the session it names.
    func toolTokenProblem(_ c: Connection, sessionID: SessionID?, toolName: String) -> String? {
        if c.kind == .mac {
            if let t = c.macToken { return sessionTokens.isValidMacToken(t) ? nil : "invalid client token" }
            if SessionTokens.enforceMac { return "missing client token" }
            return nil
        }
        if Self.appOnlyTools.contains(toolName) { return "\(toolName) can only be used from the JoinerCode app" }
        guard let sid = sessionID else {
            // A bridge that holds a session token must say which session it speaks for.
            return c.kind == .cli && c.sessionToken == nil ? nil : "this tool call needs a session id and its token"
        }
        // A removed session's token stops working; its agent processes are gone.
        if revokedSessions.contains(sid) { return "this session was removed" }
        if let t = c.sessionToken {
            return sessionTokens.isValid(t, for: sid) ? nil : "invalid session token"
        }
        if SessionTokens.grandfathered(startedAt: sessions[sid]?.startedAt, cutoff: sessionTokens.enforcedSince) { return nil }
        return SessionTokens.enforce ? "missing session token" : nil
    }

    /// For the launcher: what to give the agent of this session.
    public func sessionToken(for id: SessionID) -> String { sessionTokens.token(for: id) }
}
