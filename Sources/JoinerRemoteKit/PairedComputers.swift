import Foundation
import JoinerProtocol

/// What kind of computer a pairing is with. Picks the glyph and a few words on the phone.
public enum ComputerPlatform: String, Codable, Sendable, CaseIterable {
    case mac, windows, linux

    /// A missing or unknown value means a Mac: every computer paired before this field existed was one.
    public init(_ raw: String?) {
        self = raw.flatMap { ComputerPlatform(rawValue: $0.lowercased()) } ?? .mac
    }
}

/// One paired computer as the phone keeps it: the pairing record plus the phone's own settings for it.
public struct PairedComputer: Codable, Sendable, Hashable, Identifiable {
    /// What pairing returned (addresses, keys, device id, push key).
    public var mac: PairedMac
    /// Keychain account of this computer's device key. Each computer has its own, so forgetting one
    /// never touches another. The computer migrated from the single record keeps the old account.
    public var keyAccount: String
    /// A name the owner gave it on the phone. Nil: the computer's own name.
    public var displayName: String?
    /// Whether its pushes should alert. On for every new computer.
    public var notifications: Bool
    /// "mac", "windows" or "linux", as last learned (the pairing record's, or the computer's
    /// `FullState.host` later). Nil means a Mac.
    public var platform: String?

    public var id: String { mac.id }

    public var name: String {
        if let n = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { return n }
        return mac.name
    }

    public var kind: ComputerPlatform { ComputerPlatform(platform) }

    public init(mac: PairedMac, keyAccount: String, displayName: String? = nil, notifications: Bool = true, platform: String? = nil) {
        self.mac = mac; self.keyAccount = keyAccount; self.displayName = displayName
        self.notifications = notifications; self.platform = platform
    }

    private enum CodingKeys: String, CodingKey { case mac, keyAccount, displayName, notifications, platform }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mac = try c.decode(PairedMac.self, forKey: .mac)
        keyAccount = try c.decode(String.self, forKey: .keyAccount)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        notifications = try c.decodeIfPresent(Bool.self, forKey: .notifications) ?? true
        platform = try c.decodeIfPresent(String.self, forKey: .platform)
    }
}

/// Every paired computer in the owner's order. Pure value logic; `PairedComputerStore` reads and
/// writes it.
public struct PairedComputerList: Codable, Sendable, Hashable {
    public private(set) var computers: [PairedComputer]

    public init(_ computers: [PairedComputer] = []) {
        // One record per id, first wins (a hand-edited or doubled file must not show a computer twice).
        var seen = Set<String>()
        self.computers = computers.filter { seen.insert($0.id).inserted }
    }

    public var isEmpty: Bool { computers.isEmpty }
    public var count: Int { computers.count }
    public var ids: [String] { computers.map(\.id) }

    public subscript(id id: String) -> PairedComputer? { computers.first { $0.id == id } }

    public func index(of id: String) -> Int? { computers.firstIndex { $0.id == id } }

    /// Adds a newly paired computer at the end, or, for one already paired (scanning its code again),
    /// replaces its pairing record in place, keeping its position, name and notification setting.
    /// Returns the record it replaced, so the caller can delete that record's old device key.
    @discardableResult
    public mutating func upsert(_ mac: PairedMac, keyAccount: String, platform: String? = nil) -> PairedComputer? {
        let learned = platform ?? mac.platform
        if let i = index(of: mac.id) {
            let old = computers[i]
            computers[i].mac = mac
            computers[i].keyAccount = keyAccount
            if let learned { computers[i].platform = learned }
            return old
        }
        computers.append(PairedComputer(mac: mac, keyAccount: keyAccount, platform: learned))
        return nil
    }

    @discardableResult
    public mutating func remove(_ id: String) -> PairedComputer? {
        guard let i = index(of: id) else { return nil }
        return computers.remove(at: i)
    }

    /// The owner dragged rows (List's `onMove` offsets).
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let valid = source.filter { $0 >= 0 && $0 < computers.count }
        guard !valid.isEmpty else { return }
        let moving = valid.map { computers[$0] }
        let before = valid.filter { $0 < destination }.count
        for i in valid.sorted(by: >) { computers.remove(at: i) }
        let at = min(max(destination - before, 0), computers.count)
        computers.insert(contentsOf: moving, at: at)
    }

    /// Nil or blank goes back to the computer's own name.
    public mutating func rename(_ id: String, to name: String?) {
        guard let i = index(of: id) else { return }
        let n = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        computers[i].displayName = (n?.isEmpty ?? true) || n == computers[i].mac.name ? nil : n
    }

    public mutating func setNotifications(_ id: String, _ on: Bool) {
        guard let i = index(of: id) else { return }
        computers[i].notifications = on
    }

    /// Returns true when it changed (so the caller saves only then).
    @discardableResult
    public mutating func setPlatform(_ id: String, _ platform: String?) -> Bool {
        guard let i = index(of: id), let platform, computers[i].platform != platform else { return false }
        computers[i].platform = platform
        return true
    }

    /// The computers whose push key to try on a push, in order. A push carries its computer's id in
    /// the clear (`"c"`); pushes from an older computer don't, and then every key is tried. An id the
    /// phone doesn't know also falls back to every key.
    public func pushCandidates(computerID: String?) -> [PairedComputer] {
        if let computerID, let match = self[id: computerID] { return [match] }
        return computers
    }

    /// The computer id carried in the clear beside the sealed body of a push. Nil from older computers.
    public static func pushComputerID(_ userInfo: [AnyHashable: Any]) -> String? {
        RemotePush.computerID(userInfo)
    }
}

/// The list on disk: one JSON file in a shared directory (the App Group on the phone), so the
/// notification service extension reads the same push keys the app does.
public enum PairedComputerStore {
    public static let fileName = "paired-computers.json"
    /// The single record every earlier version kept.
    public static let legacyFileName = "paired-mac.json"
    /// The Keychain account the single device key always used.
    public static let legacyKeyAccount = "static-key"

    /// A fresh Keychain account for a new pairing's device key.
    public static func newKeyAccount() -> String { "static-key." + UUID().uuidString.lowercased() }

    /// The list made from the old single record: that computer keeps its device key.
    public static func migrate(legacy: PairedMac?) -> PairedComputerList {
        guard let legacy else { return PairedComputerList() }
        var list = PairedComputerList()
        list.upsert(legacy, keyAccount: legacyKeyAccount)
        return list
    }

    public struct Loaded: Sendable {
        public var list: PairedComputerList
        /// True when the list came from the old single record and has not been saved yet.
        public var migrated: Bool
    }

    /// The saved list; else the old single record as a one-computer list; else empty. Never writes,
    /// so the notification extension can call it too.
    public static func load(in directory: URL) -> Loaded {
        if let data = try? Data(contentsOf: directory.appending(path: fileName)),
           let list = try? JSONDecoder().decode(PairedComputerList.self, from: data) {
            return Loaded(list: PairedComputerList(list.computers), migrated: false)
        }
        let legacy = (try? Data(contentsOf: directory.appending(path: legacyFileName)))
            .flatMap { try? JSONDecoder().decode(PairedMac.self, from: $0) }
        let list = migrate(legacy: legacy)
        return Loaded(list: list, migrated: !list.isEmpty)
    }

    /// Writes the list (readable after the first unlock, out of backups: it holds push keys) and
    /// removes the old single record, so a forgotten computer can't come back from it.
    public static func save(_ list: PairedComputerList, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory.appending(path: fileName)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #if os(macOS)
        try encoder.encode(list).write(to: url, options: [.atomic])
        #else
        try encoder.encode(list).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        try? FileManager.default.removeItem(at: directory.appending(path: legacyFileName))
    }
}
