import Foundation
import CryptoKit
import JoinerRemoteKit

/// The Mac's static key as raw bytes in a file only this user can read (0600, folder 0700), like an
/// SSH host key. Created once, atomically, on first use.
///
/// A new key is made only when the file is missing. A file that exists but can't be read, or doesn't
/// hold a key, throws and is left exactly as it is: a fresh key would silently unpair every phone.
struct FileDeviceKeyStore: DeviceKeyStore {
    let url: URL

    struct Unreadable: Error, CustomStringConvertible {
        var why: String
        var description: String { "mac-static.key exists but could not be read (\(why)). It was left in place." }
    }

    func loadOrCreateDeviceKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        switch FileProbe.read(url) {
        case .data(let data):
            guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) else { throw KeyStoreError.corrupt }
            return key
        case .failed(let why):
            throw Unreadable(why: why)
        case .missing:
            break
        }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let key = Curve25519.KeyAgreement.PrivateKey()
        let tmp = url.appendingPathExtension("tmp")
        guard fm.createFile(atPath: tmp.path, contents: key.rawRepresentation, attributes: [.posixPermissions: 0o600]) else {
            throw KeyStoreError.corrupt
        }
        // `link` fails when a key appeared meanwhile, so an existing key is never replaced.
        defer { unlink(tmp.path) }
        guard link(tmp.path, url.path) == 0 else {
            let e = errno
            if e == EEXIST { return try loadOrCreateDeviceKey() }
            throw Unreadable(why: String(cString: strerror(e)))
        }
        return key
    }
}
