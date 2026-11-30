import Foundation
import JoinerProtocol

struct StoredDevice: Codable, Sendable, Identifiable {
    var id: DeviceID
    var name: String
    var model: String?
    var publicKey: Data
    var pairedAt: Date
    var lastSeenAt: Date?
    var lastAddress: String?
    var readOnly: Bool = false
    var pushToken: String?
    var pushEnvironment: String?
    /// Key the phone opens push payloads with. The file is 0600.
    var pushKey: Data
    // Files written before Live Activities were removed may still hold `activityStartToken`,
    // `activityTokens` and `activityEnvironment`. Decoding skips unknown keys, so those rows still
    // load, and the next save writes them without the tokens.

    func info(online: Bool) -> DeviceInfo {
        DeviceInfo(id: id, name: name, model: model, pairedAt: pairedAt, lastSeenAt: lastSeenAt, lastAddress: lastAddress,
                   readOnly: readOnly, pushEnabled: pushToken != nil, online: online)
    }
}

enum DeviceStoreError: Error, CustomStringConvertible {
    /// The file exists but could not be read; saving now would replace every pairing with this table.
    case unreadable(String)
    var description: String {
        switch self {
        case .unreadable(let why): "devices.json could not be read (\(why)), so it is not being saved over"
        }
    }
}

/// devices.json: public keys and metadata, mode 0600.
///
/// A missing file is an empty table. A file that exists but can't be read leaves the table empty and
/// refuses every save until a reload succeeds. A file that reads but doesn't decode is copied aside
/// (`devices.json.unreadable-<time>`); the rows that do decode are kept.
struct DeviceStore {
    let url: URL
    private(set) var devices: [StoredDevice]
    /// Set while the file exists but couldn't be read.
    private(set) var loadError: String?
    /// Where a damaged file was copied, for the log.
    private(set) var setAside: URL?

    init(directory: URL) {
        url = directory.appending(path: "devices.json")
        devices = []
        load()
    }

    /// Tries again after an unreadable file. True when the table is usable now.
    mutating func reloadIfUnreadable() -> Bool {
        guard loadError != nil else { return true }
        load()
        return loadError == nil
    }

    private mutating func load() {
        loadError = nil
        let data: Data
        switch FileProbe.read(url) {
        case .missing: devices = []; return
        case .failed(let why): devices = []; loadError = why; return
        case .data(let d): data = d
        }
        struct Row: Decodable {
            let device: StoredDevice?
            init(from decoder: Decoder) throws { device = try? StoredDevice(from: decoder) }
        }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let rows = try? dec.decode([Row].self, from: data) {
            devices = rows.compactMap(\.device)
            if devices.count == rows.count { return }
        } else {
            devices = []
        }
        // Damaged: keep a copy before the next save rewrites it with what could be read. Without a
        // copy, saving would lose the rows that didn't decode, so the table stays unsaveable.
        setAside = FileProbe.setAside(url, data: data)
        if setAside == nil { loadError = "damaged, and a copy could not be kept" }
    }

    func device(publicKey: Data) -> StoredDevice? { devices.first { $0.publicKey == publicKey } }
    func device(id: DeviceID) -> StoredDevice? { devices.first { $0.id == id } }

    mutating func upsert(_ d: StoredDevice) {
        if let i = devices.firstIndex(where: { $0.id == d.id }) { devices[i] = d } else { devices.append(d) }
    }

    mutating func update(_ id: DeviceID, _ change: (inout StoredDevice) -> Void) {
        guard let i = devices.firstIndex(where: { $0.id == id }) else { return }
        change(&devices[i])
    }

    mutating func remove(id: DeviceID?) -> [DeviceID] {
        let gone = devices.filter { id == nil || $0.id == id }.map(\.id)
        devices.removeAll { gone.contains($0.id) }
        return gone
    }

    func save() throws {
        if let loadError { throw DeviceStoreError.unreadable(loadError) }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(devices)
        let tmp = dir.appending(path: ".devices.json.tmp")
        // Created 0600 before the secrets go in, so they are never readable by others, even briefly.
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: tmp)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        chmod(url.path, 0o600)
    }
}

/// Reads a file telling "not there" apart from "there but unreadable".
enum FileProbe {
    enum Result { case missing, failed(String), data(Data) }

    static func read(_ url: URL) -> Result {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            let e = errno
            return e == ENOENT ? .missing : .failed(String(cString: strerror(e)))
        }
        do { return .data(try Data(contentsOf: url)) } catch { return .failed(error.localizedDescription) }
    }

    /// Copies a damaged file next to itself with a timestamp, mode 0600. Returns the copy.
    @discardableResult
    static func setAside(_ url: URL, data: Data) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let copy = url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".unreadable-" + f.string(from: Date()))
        guard FileManager.default.createFile(atPath: copy.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return nil }
        return copy
    }
}
