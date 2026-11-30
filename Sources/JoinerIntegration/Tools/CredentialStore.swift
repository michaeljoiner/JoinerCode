import Foundation
import JoinerAppDev
import Security

/// Source of App Store Connect API credentials.
public protocol ASCCredentialStore: Sendable {
    /// Nil when nothing is stored.
    func load() throws -> ASCCredentials?
    func save(_ c: ASCCredentials) throws
    func delete() throws
}

public extension ASCCredentialStore {
    func save(_ c: ASCCredentials) throws { throw ToolError("This credential store is read only.") }
    func delete() throws { throw ToolError("This credential store is read only.") }
}

/// Reads the generic-password item with service "com.joinercode.asc".
/// The secret is JSON: `{"keyID": "...", "issuerID": "..."?, "p8": "-----BEGIN PRIVATE KEY-----..."}`.
public struct KeychainASCCredentialStore: ASCCredentialStore {
    public static let service = "com.joinercode.asc"
    public init() {}

    public func load() throws -> ASCCredentials? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw ToolError("Could not read the App Store Connect key from the Keychain (status \(status)).")
        }
        return try Self.parse(data)
    }

    static func parse(_ data: Data) throws -> ASCCredentials {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ToolError("The stored App Store Connect key is not valid JSON. Re-add it in Settings › App Store Connect.")
        }
        let pem = (obj["p8"] ?? obj["privateKey"] ?? obj["p8PEM"]) as? String
        guard let keyID = obj["keyID"] as? String, !keyID.isEmpty, let pem, !pem.isEmpty else {
            throw ToolError("The stored App Store Connect key is missing keyID or p8. Re-add it in Settings › App Store Connect.")
        }
        let issuer = (obj["issuerID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ASCCredentials(keyID: keyID, issuerID: issuer, privateKeyPEM: pem)
    }
}

// MARK: Saving (Settings › App Store Connect)

extension KeychainASCCredentialStore {
    /// Stores the key as the JSON that `load` reads. The p8 text goes into the Keychain only.
    public func save(_ c: ASCCredentials) throws {
        var obj: [String: Any] = ["keyID": c.keyID, "p8": c.privateKeyPEM]
        if let i = c.issuerID, !i.isEmpty { obj["issuerID"] = i }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        try KeychainItem.save(data, service: Self.service, label: "JoinerCode App Store Connect key")
    }

    public func delete() throws { try KeychainItem.delete(service: Self.service) }

    /// `AuthKey_<KEYID>.p8` files in Apple's usual folder, `~/.appstoreconnect/private_keys`. Only names are listed;
    /// a file is read when the user picks it to import.
    public static func standardKeyFiles(directory: String = ("~/.appstoreconnect/private_keys" as NSString).expandingTildeInPath) -> [StandardKeyFile] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
        return names.compactMap { n in
            guard n.hasPrefix("AuthKey_"), n.hasSuffix(".p8") else { return nil }
            let id = String(n.dropFirst("AuthKey_".count).dropLast(".p8".count))
            return id.isEmpty ? nil : StandardKeyFile(keyID: id, path: directory + "/" + n)
        }
    }

    /// Reads a .p8 the user chose and checks that it parses as a private key. Does not store it.
    public static func credentials(fromP8 path: String, keyID: String, issuerID: String?) throws -> ASCCredentials {
        guard let pem = try? String(contentsOfFile: (path as NSString).expandingTildeInPath, encoding: .utf8), pem.contains("PRIVATE KEY") else {
            throw ToolError("That file is not a .p8 private key.")
        }
        let c = ASCCredentials(keyID: keyID, issuerID: issuerID?.isEmpty == true ? nil : issuerID, privateKeyPEM: pem)
        do { _ = try ASCJWT.makeToken(c) } catch { throw ToolError("The key could not be read: \(error)") }
        return c
    }
}

public struct StandardKeyFile: Sendable, Equatable, Identifiable {
    public var keyID: String
    public var path: String
    public var id: String { keyID }
}

/// Google Play service account JSON (optional). Stored whole in the Keychain.
public protocol PlayCredentialStore: Sendable {
    func load() throws -> PlayServiceAccount?
    /// Validates and stores the service account JSON; returns the account email.
    func save(json: Data) throws -> String
    func delete() throws
}

public extension PlayCredentialStore {
    func save(json: Data) throws -> String { throw ToolError("This credential store is read only.") }
    func delete() throws { throw ToolError("This credential store is read only.") }
}

public struct KeychainPlayCredentialStore: PlayCredentialStore {
    public static let service = "com.joinercode.play"
    public init() {}

    public func load() throws -> PlayServiceAccount? {
        guard let data = try KeychainItem.read(service: Self.service) else { return nil }
        return try PlayServiceAccount.parse(data)
    }

    /// Validates the JSON, then stores it. Returns the account email for display.
    public func save(json: Data) throws -> String {
        let account = try PlayServiceAccount.parse(json)
        try KeychainItem.save(json, service: Self.service, label: "JoinerCode Google Play service account")
        return account.clientEmail
    }

    public func delete() throws { try KeychainItem.delete(service: Self.service) }
}

enum KeychainItem {
    static func read(service: String) throws -> Data? {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                  kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var item: CFTypeRef?
        let s = SecItemCopyMatching(q as CFDictionary, &item)
        if s == errSecItemNotFound { return nil }
        guard s == errSecSuccess, let d = item as? Data else { throw ToolError("Could not read the Keychain item (status \(s)).") }
        return d
    }

    static func save(_ data: Data, service: String, label: String) throws {
        let match: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        let update: [CFString: Any] = [kSecValueData: data]
        var s = SecItemUpdate(match as CFDictionary, update as CFDictionary)
        if s == errSecItemNotFound {
            var add = match
            add[kSecValueData] = data
            add[kSecAttrLabel] = label
            add[kSecAttrAccount] = service
            s = SecItemAdd(add as CFDictionary, nil)
        }
        guard s == errSecSuccess else { throw ToolError("Could not save to the Keychain (status \(s)).") }
    }

    static func delete(service: String) throws {
        let s = SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
        guard s == errSecSuccess || s == errSecItemNotFound else { throw ToolError("Could not remove the Keychain item (status \(s)).") }
    }
}
