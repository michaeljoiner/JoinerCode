import Foundation
import CryptoKit

/// Key material supplied by the caller. Never logged; `description` redacts the key.
public struct ASCCredentials: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var keyID: String
    /// Nil for individual API keys (token uses `sub: "user"` instead of `iss`).
    public var issuerID: String?
    public var privateKeyPEM: String

    public init(keyID: String, issuerID: String?, privateKeyPEM: String) {
        self.keyID = keyID; self.issuerID = issuerID; self.privateKeyPEM = privateKeyPEM
    }
    public var description: String { "ASCCredentials(keyID: \(keyID), issuerID: \(issuerID ?? "individual"), key: <redacted>)" }
    public var debugDescription: String { description }
}

public enum ASCJWT {
    public static let audience = "appstoreconnect-v1"
    /// Apple rejects tokens valid for more than 20 minutes.
    public static let lifetime: TimeInterval = 19 * 60

    public static func makeToken(_ c: ASCCredentials, now: Date = .now) throws -> String {
        let key: P256.Signing.PrivateKey
        do { key = try P256.Signing.PrivateKey(pemRepresentation: c.privateKeyPEM) }
        catch { throw AppDevError.invalid("could not read the .p8 private key (expected a PKCS#8 EC P-256 PEM)") }
        let iat = Int(now.timeIntervalSince1970)
        var claims: [String: Any] = ["iat": iat, "exp": iat + Int(lifetime), "aud": audience]
        if let iss = c.issuerID { claims["iss"] = iss } else { claims["sub"] = "user" }
        let header: [String: Any] = ["alg": "ES256", "kid": c.keyID, "typ": "JWT"]
        func enc(_ o: [String: Any]) throws -> String {
            base64url(try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]))
        }
        let signingInput = try enc(header) + "." + enc(claims)
        let sig = try key.signature(for: Data(signingInput.utf8))
        return signingInput + "." + base64url(sig.rawRepresentation)
    }

    public static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    public static func decodeBase64url(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }

    /// Verifies the signature with the matching public key. Used by tests and key validation.
    public static func verify(_ token: String, publicKey: P256.Signing.PublicKey) -> Bool {
        let parts = token.split(separator: ".").map(String.init)
        guard parts.count == 3, let sigData = decodeBase64url(parts[2]),
              let sig = try? P256.Signing.ECDSASignature(rawRepresentation: sigData) else { return false }
        return publicKey.isValidSignature(sig, for: Data((parts[0] + "." + parts[1]).utf8))
    }
}

/// Caches a token until a minute before it expires.
public final class ASCTokenProvider: @unchecked Sendable {
    private let credentials: ASCCredentials
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: (token: String, expires: Date)?

    public init(_ credentials: ASCCredentials, clock: @escaping @Sendable () -> Date = { .now }) {
        self.credentials = credentials; self.clock = clock
    }

    public func token() throws -> String {
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        if let c = cached, c.expires.timeIntervalSince(now) > 60 { return c.token }
        let t = try ASCJWT.makeToken(credentials, now: now)
        cached = (t, now.addingTimeInterval(ASCJWT.lifetime))
        return t
    }
    public func invalidate() { lock.lock(); cached = nil; lock.unlock() }
}
