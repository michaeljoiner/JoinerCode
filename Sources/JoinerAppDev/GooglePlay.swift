import Foundation
import Security

// Google Play Developer API (androidpublisher v3) with a service account: an RS256 JWT is traded
// for an OAuth token, then an edit is opened, listings and images are changed, and the edit is
// committed. Nothing goes live until the commit.

/// The parts of a Google service account JSON key this code uses. `description` hides the key.
public struct PlayServiceAccount: Sendable, CustomStringConvertible {
    public var clientEmail: String
    public var privateKeyPEM: String
    public var tokenURI: String
    public var projectID: String?

    public static func parse(_ data: Data) throws -> PlayServiceAccount {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppDevError.invalid("The service account file is not JSON.")
        }
        guard (o["type"] as? String) == nil || (o["type"] as? String) == "service_account" else {
            throw AppDevError.invalid("This JSON is not a service account key (type is \(o["type"] as? String ?? "?")).")
        }
        guard let email = o["client_email"] as? String, !email.isEmpty, let key = o["private_key"] as? String, key.contains("PRIVATE KEY") else {
            throw AppDevError.invalid("The service account JSON needs client_email and private_key.")
        }
        return PlayServiceAccount(clientEmail: email, privateKeyPEM: key,
                                  tokenURI: (o["token_uri"] as? String) ?? "https://oauth2.googleapis.com/token",
                                  projectID: o["project_id"] as? String)
    }
    public var description: String { "PlayServiceAccount(\(clientEmail), key: <redacted>)" }
}

public enum PlayJWT {
    public static let scope = "https://www.googleapis.com/auth/androidpublisher"

    /// RSA private key from a PEM. Google keys are PKCS#8; Security wants the PKCS#1 key inside it.
    public static func privateKey(pem: String) throws -> SecKey {
        let b64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let der = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { throw AppDevError.invalid("The private key is not valid base64 PEM.") }
        let pkcs1 = pem.contains("BEGIN RSA PRIVATE KEY") ? der : (try pkcs1FromPKCS8(der))
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attrs as CFDictionary, &err) else {
            throw AppDevError.invalid("Could not read the RSA private key in the service account file.")
        }
        return key
    }

    /// PrivateKeyInfo ::= SEQUENCE { INTEGER version, SEQUENCE algorithm, OCTET STRING privateKey }.
    static func pkcs1FromPKCS8(_ der: Data) throws -> Data {
        var r = DERReader([UInt8](der))
        let outer = try r.read(tag: 0x30)
        var inner = DERReader(outer)
        _ = try inner.read(tag: 0x02)
        _ = try inner.read(tag: 0x30)
        return Data(try inner.read(tag: 0x04))
    }

    public static func assertion(_ a: PlayServiceAccount, now: Date = .now) throws -> String {
        let iat = Int(now.timeIntervalSince1970)
        let header: [String: Any] = ["alg": "RS256", "typ": "JWT"]
        let claims: [String: Any] = ["iss": a.clientEmail, "scope": scope, "aud": a.tokenURI, "iat": iat, "exp": iat + 3600]
        func enc(_ o: [String: Any]) throws -> String { ASCJWT.base64url(try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) }
        let input = try enc(header) + "." + enc(claims)
        let key = try privateKey(pem: a.privateKeyPEM)
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, &err) as Data? else {
            throw AppDevError.invalid("Could not sign the service account token.")
        }
        return input + "." + ASCJWT.base64url(sig)
    }
}

struct DERReader {
    let bytes: [UInt8]
    var i = 0
    init(_ b: [UInt8]) { bytes = b }
    mutating func read(tag: UInt8) throws -> [UInt8] {
        guard i < bytes.count, bytes[i] == tag else { throw AppDevError.invalid("Unexpected key format (DER tag).") }
        i += 1
        guard i < bytes.count else { throw AppDevError.invalid("Truncated key.") }
        var len = Int(bytes[i]); i += 1
        if len & 0x80 != 0 {
            let n = len & 0x7f
            guard n > 0, n <= 4, i + n <= bytes.count else { throw AppDevError.invalid("Bad key length.") }
            len = 0
            for _ in 0..<n { len = (len << 8) | Int(bytes[i]); i += 1 }
        }
        guard i + len <= bytes.count else { throw AppDevError.invalid("Truncated key.") }
        defer { i += len }
        return Array(bytes[i..<(i + len)])
    }
}

/// Image slots in a Play listing.
public enum PlayImageType: String, Sendable, CaseIterable {
    case phoneScreenshots, sevenInchScreenshots, tenInchScreenshots, featureGraphic, icon
}

public struct PlayListingText: Sendable, Equatable {
    public var title: String
    public var shortDescription: String
    public var fullDescription: String
    /// Play limits: title 30, short description 80, full description 4000.
    public static func from(_ l: LocaleListing) -> PlayListingText {
        PlayListingText(title: String(l.name.prefix(30)),
                        shortDescription: String((l.promotionalText.isEmpty ? l.subtitle : l.promotionalText).prefix(80)),
                        fullDescription: String(l.description.prefix(4000)))
    }
}

public actor GooglePlayPublisher {
    public static let base = "https://androidpublisher.googleapis.com/androidpublisher/v3/applications/"
    public static let uploadBase = "https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/"

    private let account: PlayServiceAccount
    private let http: any HTTPClient
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async -> Void
    private let maxRetries: Int
    private var token: (value: String, expires: Date)?

    public init(account: PlayServiceAccount, http: any HTTPClient = URLSessionHTTPClient(), clock: @escaping @Sendable () -> Date = { .now },
                maxRetries: Int = 4, sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.account = account; self.http = http; self.clock = clock; self.maxRetries = maxRetries; self.sleep = sleep
    }

    public func accessToken() async throws -> String {
        if let t = token, t.expires.timeIntervalSince(clock()) > 60 { return t.value }
        guard let url = URL(string: account.tokenURI) else { throw AppDevError.invalid("bad token_uri") }
        let jwt = try PlayJWT.assertion(account, now: clock())
        var comps = URLComponents()
        comps.queryItems = [URLQueryItem(name: "grant_type", value: "urn:ietf:params:oauth:grant-type:jwt-bearer"),
                            URLQueryItem(name: "assertion", value: jwt)]
        let r = try await http.send(HTTPRequest(method: "POST", url: url, headers: ["Content-Type": "application/x-www-form-urlencoded"],
                                                body: Data((comps.percentEncodedQuery ?? "").utf8)))
        guard (200..<300).contains(r.status),
              let o = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any], let t = o["access_token"] as? String else {
            throw AppDevError.http(status: r.status, body: "Google token request failed: " + String(decoding: r.body.prefix(300), as: UTF8.self))
        }
        let ttl = (o["expires_in"] as? Double) ?? 3600
        token = (t, clock().addingTimeInterval(ttl))
        return t
    }

    func call(_ method: String, _ urlString: String, json: [String: Any]? = nil, body: Data? = nil, contentType: String? = nil) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw AppDevError.invalid("bad URL \(urlString)") }
        var headers: [String: String] = [:]
        var payload = body
        if let json { payload = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]); headers["Content-Type"] = "application/json" }
        else if let contentType { headers["Content-Type"] = contentType }
        // Same policy as App Store Connect: transport errors and 429 always, 5xx except for POST, one token refresh on 401.
        var attempt = 0
        var refreshed = false
        while true {
            headers["Authorization"] = "Bearer " + (try await accessToken())
            let r: HTTPResponse
            do { r = try await http.send(HTTPRequest(method: method, url: url, headers: headers, body: payload)) }
            catch {
                guard HTTPRetry.isTransient(error), attempt < maxRetries else { throw error }
                await sleep(HTTPRetry.backoff(attempt: attempt)); attempt += 1
                continue
            }
            if (200..<300).contains(r.status) { return (try? JSONSerialization.jsonObject(with: r.body) as? [String: Any]) ?? [:] }
            if r.status == 401 && !refreshed { refreshed = true; token = nil; continue }
            if HTTPRetry.shouldRetry(status: r.status, method: method), attempt < maxRetries {
                let retryAfter = r.headers.first { $0.key.lowercased() == "retry-after" }.flatMap { Double($0.value) }
                await sleep(HTTPRetry.backoff(attempt: attempt, retryAfter: retryAfter)); attempt += 1
                continue
            }
            let msg = ((try? JSONSerialization.jsonObject(with: r.body) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
            throw AppDevError.http(status: r.status, body: msg ?? String(decoding: r.body.prefix(300), as: UTF8.self))
        }
    }

    static func path(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? s }

    public func insertEdit(package: String) async throws -> String {
        let o = try await call("POST", Self.base + Self.path(package) + "/edits", json: [:])
        guard let id = o["id"] as? String else { throw AppDevError.parse("Play edit has no id") }
        return id
    }

    public func deleteEdit(package: String, editID: String) async {
        _ = try? await call("DELETE", Self.base + Self.path(package) + "/edits/" + Self.path(editID))
    }

    public func updateListing(package: String, editID: String, language: String, _ t: PlayListingText) async throws {
        var body: [String: Any] = ["language": language]
        if !t.title.isEmpty { body["title"] = t.title }
        if !t.shortDescription.isEmpty { body["shortDescription"] = t.shortDescription }
        if !t.fullDescription.isEmpty { body["fullDescription"] = t.fullDescription }
        _ = try await call("PATCH", Self.base + Self.path(package) + "/edits/\(Self.path(editID))/listings/\(Self.path(language))", json: body)
    }

    public func deleteAllImages(package: String, editID: String, language: String, type: PlayImageType) async throws {
        _ = try await call("DELETE", Self.base + Self.path(package) + "/edits/\(Self.path(editID))/listings/\(Self.path(language))/\(type.rawValue)")
    }

    public func uploadImage(package: String, editID: String, language: String, type: PlayImageType, data: Data, mime: String) async throws {
        _ = try await call("POST", Self.uploadBase + Self.path(package) + "/edits/\(Self.path(editID))/listings/\(Self.path(language))/\(type.rawValue)?uploadType=media",
                           body: data, contentType: mime)
    }

    public func commit(package: String, editID: String) async throws {
        _ = try await call("POST", Self.base + Self.path(package) + "/edits/\(Self.path(editID)):commit")
    }

    /// Checks the key and, with a package, that the account can open an edit on it (deleted right after).
    public func check(package: String?) async throws -> String {
        _ = try await accessToken()
        guard let package, !package.isEmpty else { return "Signed in as \(account.clientEmail)." }
        let edit = try await insertEdit(package: package)
        await deleteEdit(package: package, editID: edit)
        return "Signed in as \(account.clientEmail); it can edit \(package)."
    }
}

/// Plans and runs a Play listing upload from `.joiner/store`.
public enum PlayStoreUpload {
    /// Android screenshots: images that fit no App Store size. Folder names with "tablet" go to the
    /// 10-inch slot, the rest to phone. Max 8 per slot.
    public static func imageSlots(_ images: [StoreImage]) -> [String: [PlayImageType: [StoreImage]]] {
        var out: [String: [PlayImageType: [StoreImage]]] = [:]
        for img in images where img.size != nil && !StorePreflight.isAppleFolder(img.deviceFolder) {
            let type: PlayImageType = img.deviceFolder.lowercased().contains("tablet") ? .tenInchScreenshots : .phoneScreenshots
            out[img.locale, default: [:]][type, default: []].append(img)
        }
        return out
    }

    public static func problems(_ slots: [String: [PlayImageType: [StoreImage]]]) -> [String] {
        var p: [String] = []
        for (loc, bySlot) in slots.sorted(by: { $0.key < $1.key }) {
            for (type, imgs) in bySlot.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                let rule = type == .tenInchScreenshots ? PlayScreenshotSpec.tablet10 : PlayScreenshotSpec.phone
                if imgs.count > rule.maxCount { p.append("\(loc) \(type.rawValue): \(imgs.count) images, Play takes at most \(rule.maxCount).") }
                if imgs.count < rule.minCount { p.append("\(loc) \(type.rawValue): \(imgs.count) images, Play needs at least \(rule.minCount).") }
                for i in imgs { for x in PlayScreenshotSpec.validate(i.size ?? PixelSize(0, 0), against: rule) { p.append("\(loc)/\(i.deviceFolder)/\(i.fileName): \(x)") } }
            }
        }
        return p
    }

    public static func run(publisher: GooglePlayPublisher, package: String, listing: [String: LocaleListing],
                           slots: [String: [PlayImageType: [StoreImage]]],
                           readFile: @Sendable (String) throws -> Data = { try Data(contentsOf: URL(fileURLWithPath: $0)) }) async throws -> [String] {
        let edit = try await publisher.insertEdit(package: package)
        var lines: [String] = []
        do {
            for (lang, l) in listing.sorted(by: { $0.key < $1.key }) {
                try await publisher.updateListing(package: package, editID: edit, language: lang, PlayListingText.from(l))
                lines.append("\(lang): title and descriptions")
            }
            for (lang, bySlot) in slots.sorted(by: { $0.key < $1.key }) {
                for (type, imgs) in bySlot.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                    try await publisher.deleteAllImages(package: package, editID: edit, language: lang, type: type)
                    for img in imgs.prefix(8) {
                        let mime = img.path.lowercased().hasSuffix(".png") ? "image/png" : "image/jpeg"
                        try await publisher.uploadImage(package: package, editID: edit, language: lang, type: type, data: try readFile(img.path), mime: mime)
                    }
                    lines.append("\(lang): \(min(imgs.count, 8)) \(type.rawValue)")
                }
            }
            try await publisher.commit(package: package, editID: edit)
            lines.append("Committed edit \(edit).")
            return lines
        } catch {
            await publisher.deleteEdit(package: package, editID: edit)
            throw error
        }
    }
}
