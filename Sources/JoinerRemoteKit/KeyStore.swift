import Foundation
import CryptoKit
import Security

public protocol DeviceKeyStore: Sendable {
    func loadOrCreateDeviceKey() throws -> Curve25519.KeyAgreement.PrivateKey
}

public enum KeyStoreError: Error, Sendable, CustomStringConvertible {
    case keychain(OSStatus)
    case corrupt
    public var description: String {
        switch self {
        case .keychain(let s): "Keychain error \(s)"
        case .corrupt: "stored key is unreadable"
        }
    }
}

/// Curve25519 key in a generic password item of the Keychain. On iOS it is readable after the first
/// unlock and never leaves this device. On macOS it lives in the login keychain.
public struct KeychainDeviceKeyStore: DeviceKeyStore {
    private let service: String
    private let account: String

    public init(service: String = "com.joinercode.device") {
        self.init(service: service, account: "static-key")
    }

    public init(service: String, account: String) {
        self.service = service; self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func loadOrCreateDeviceKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        var read = query
        read[kSecReturnData as String] = true
        read[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(read as CFDictionary, &out)
        if status == errSecSuccess {
            guard let data = out as? Data, let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) else {
                throw KeyStoreError.corrupt
            }
            return key
        }
        guard status == errSecItemNotFound else { throw KeyStoreError.keychain(status) }
        let key = Curve25519.KeyAgreement.PrivateKey()
        var add = query
        add[kSecValueData as String] = key.rawRepresentation
        #if os(iOS) || os(watchOS)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let st = SecItemAdd(add as CFDictionary, nil)
        guard st == errSecSuccess else { throw KeyStoreError.keychain(st) }
        return key
    }
}

/// Keeps the key in memory only. For tests and previews.
public final class InMemoryDeviceKeyStore: DeviceKeyStore {
    private let key: Curve25519.KeyAgreement.PrivateKey
    public init(key: Curve25519.KeyAgreement.PrivateKey = .init()) { self.key = key }
    public func loadOrCreateDeviceKey() throws -> Curve25519.KeyAgreement.PrivateKey { key }
}
