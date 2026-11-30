import Foundation

// simslim (https://github.com/mobai-app/simslim) turns off the launchd services a simulator doesn't need,
// which cuts its memory about fourfold. JoinerCode drives the CLI with --json and never depends on it:
// when it is missing or a command fails, simulators run stock and the device cap stays at two.

// MARK: JSON models (simslim 0.14 output.go, measure.go)

/// `simslim measure --json`: the summed phys_footprint of one booted simulator's launchd tree.
public struct SimSlimMeasurement: Sendable, Codable, Hashable {
    public var processes: Int
    public var bytes: Int64
    public var cpu: Double?
    public init(processes: Int, bytes: Int64, cpu: Double? = nil) { self.processes = processes; self.bytes = bytes; self.cpu = cpu }
}

/// One entry of `simslim list --json` (and of `top --json`'s `sims`).
public struct SimSlimDevice: Sendable, Codable, Hashable {
    public var udid: String
    public var name: String
    public var state: String
    public var platform: String?
    public var osVersion: String?
    /// Only for booted simulators: launchd state can't be read while one is shut down.
    public var managedDisabled: Int?
    public var managedTotal: Int?
    public var memory: SimSlimMeasurement?
    public var isBooted: Bool { state == "Booted" }
}

/// One category of `simslim profiles --json`: what a slim boot turns off, in feature-sized groups.
public struct SimSlimCategory: Sendable, Codable, Hashable {
    public var id: String
    public var name: String
    public var description: String?
    public var downside: String?
    public var approxMemoryMB: Int?
    public var labels: [String]
}

/// One feature of `simslim doctor --list --json`: the daemons one testable capability needs.
public struct SimSlimFeature: Sendable, Codable, Hashable {
    public var id: String
    public var name: String
    public var labels: [String]
}

/// `simslim status <udid> --json [--dropped]`.
public struct SimSlimStatus: Sendable, Codable, Hashable {
    public struct Dropped: Sendable, Codable, Hashable {
        public var id: String
        public var name: String?
        public var downside: String?
        public var labels: [String]
    }
    public var managedDisabled: Int
    public var managedTotal: Int
    public var booted: Bool?
    public var persistent: Bool?
    /// "stock", "slim" or "partial".
    public var verdict: String?
    public var dropped: [Dropped]?
}

/// `simslim doctor <udid> --requires ... --json`.
public struct SimSlimDoctor: Sendable, Codable, Hashable {
    public struct Feature: Sendable, Codable, Hashable {
        public var id: String
        public var name: String?
        public var ok: Bool
        public var disabled: [String]?
    }
    public var udid: String?
    public var ok: Bool
    public var features: [Feature]
    public var broken: [Feature] { features.filter { !$0.ok } }
}

/// `simslim enable|disable <udid> <ids> --json`.
public struct SimSlimServices: Sendable, Codable, Hashable {
    public var action: String
    public var udid: String
    public var live: Bool
    public var labels: [String]?
    public var notStarted: [String]?
    public var stillEnabled: [String]?
}

/// The services catalog: categories and doctor features. Read once per daemon run.
public struct SimSlimCatalog: Sendable, Hashable {
    public var categories: [SimSlimCategory]
    public var features: [SimSlimFeature]
    public init(categories: [SimSlimCategory], features: [SimSlimFeature]) { self.categories = categories; self.features = features }

    public var categoryIDs: [String] { categories.map(\.id) }
    public func category(_ id: String) -> SimSlimCategory? { categories.first { $0.id == id } }
    public func feature(_ id: String) -> SimSlimFeature? { features.first { $0.id == id } }

    /// The fewest categories whose labels cover a feature's daemons (greedy cover: most labels first, then
    /// the cheapest by memory, then the catalog order). A category id is returned as itself; an unknown id
    /// maps to nothing.
    public func categories(for need: String) -> [String] {
        if category(need) != nil { return [need] }
        guard let f = feature(need) else { return [] }
        var left = Set(f.labels)
        var picked: [String] = []
        while !left.isEmpty {
            let scored = categories.enumerated().map { i, c in (i: i, c: c, n: Set(c.labels).intersection(left).count) }
                .filter { $0.n > 0 && !picked.contains($0.c.id) }
            guard let best = scored.min(by: { a, b in
                if a.n != b.n { return a.n > b.n }
                let ma = a.c.approxMemoryMB ?? .max, mb = b.c.approxMemoryMB ?? .max
                return ma != mb ? ma < mb : a.i < b.i
            }) else { break }   // a label no category lists: simslim never turns it off
            picked.append(best.c.id)
            left.subtract(best.c.labels)
        }
        return picked
    }

    /// Categories for a set of needs, in catalog order.
    public func categories(for needs: some Sequence<String>) -> [String] {
        let all = Set(needs.flatMap { categories(for: $0) })
        return categoryIDs.filter(all.contains)
    }

    /// Categories left fully on, given the daemons a status says are off.
    public func keptCategories(dropped: [SimSlimStatus.Dropped]) -> [String] {
        let off = Set(dropped.map(\.id))
        return categoryIDs.filter { !off.contains($0) }
    }

    /// Memory a slim boot saves in the categories it leaves off (simslim's estimates; not strictly additive).
    public func savingMB(keeping kept: Set<String>) -> Int {
        categories.filter { !kept.contains($0.id) }.reduce(0) { $0 + ($1.approxMemoryMB ?? 0) }
    }
}

// MARK: CLI wrapper

public struct SimSlim: Sendable {
    public static let installHint = "Install it with: brew install mobai-app/tap/simslim"
    public static let defaultSearchPaths = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/go/bin"]

    public let runner: any CommandRunner
    /// Absolute path of the simslim binary.
    public let executable: String

    public init(runner: any CommandRunner, executable: String) {
        self.runner = runner; self.executable = executable
    }

    /// The installed binary, or nil. Looks in Homebrew's folders and PATH; no process is started.
    public static func locate(searchPaths: [String] = defaultSearchPaths,
                              environmentPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
        let env = (environmentPath ?? "").split(separator: ":").map(String.init)
        for dir in searchPaths + env where !dir.isEmpty {
            let p = dir + "/simslim"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Runs `simslim <args> --json`. Progress chatter goes to stderr, JSON to stdout.
    func json(_ args: [String], timeout: TimeInterval) async throws -> Data {
        try await plain(args + ["--json"], timeout: timeout)
    }

    /// Runs `simslim <args>` and returns stdout. `on` and `off` take no --json.
    @discardableResult
    func plain(_ args: [String], timeout: TimeInterval) async throws -> Data {
        let spec = CommandSpec(executable, args, timeout: timeout)
        let r = try await runner.run(spec)
        if r.timedOut { throw AppDevError.timedOut(command: "simslim " + (args.first ?? "")) }
        // doctor exits non-zero when a feature is broken, but still prints its JSON.
        if r.exitCode != 0 && (args.first != "doctor" || r.stdout.isEmpty) {
            let msg = (r.err.isEmpty ? r.out : r.err).trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppDevError.commandFailed(command: "simslim " + (args.first ?? ""), exitCode: r.exitCode, stderr: String(msg.suffix(400)))
        }
        return r.stdout
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data, _ what: String) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw AppDevError.parse("simslim \(what) --json: \(error)") }
    }

    // Read-only

    public func list(bootedOnly: Bool = false) async throws -> [SimSlimDevice] {
        try Self.decode([SimSlimDevice].self, try await json(["list"] + (bootedOnly ? ["--booted"] : []), timeout: 40), "list")
    }

    public func catalog() async throws -> SimSlimCatalog {
        let cats = try Self.decode([SimSlimCategory].self, try await json(["profiles"], timeout: 20), "profiles")
        let feats = try Self.decode([SimSlimFeature].self, try await json(["doctor", "--list"], timeout: 20), "doctor --list")
        return SimSlimCatalog(categories: cats, features: feats)
    }

    public func status(_ udid: String, dropped: Bool = true) async throws -> SimSlimStatus {
        try Self.decode(SimSlimStatus.self, try await json(["status", udid] + (dropped ? ["--dropped"] : []), timeout: 40), "status")
    }

    public func measure(_ udid: String) async throws -> SimSlimMeasurement {
        try Self.decode(SimSlimMeasurement.self, try await json(["measure", udid], timeout: 40), "measure")
    }

    public func doctor(_ udid: String, requires: [String]) async throws -> SimSlimDoctor {
        guard !requires.isEmpty else { return SimSlimDoctor(udid: udid, ok: true, features: []) }
        return try Self.decode(SimSlimDoctor.self, try await json(["doctor", udid, "--requires", requires.joined(separator: ",")], timeout: 40), "doctor")
    }

    // Live changes (booted simulator, no reboot)

    public func enable(_ udid: String, _ ids: [String]) async throws -> SimSlimServices {
        try Self.decode(SimSlimServices.self, try await json(["enable", udid, ids.joined(separator: ",")], timeout: 180), "enable")
    }

    public func disable(_ udid: String, _ ids: [String]) async throws -> SimSlimServices {
        try Self.decode(SimSlimServices.self, try await json(["disable", udid, ids.joined(separator: ",")], timeout: 180), "disable")
    }

    // Profile changes

    /// `on` and `off` took 6 to 7 s here (shutdown, offline write, boot); a first boot can take a minute.
    /// Shorter than sim_boot's own 240 s so a stuck simslim leaves time to boot stock instead.
    static let profileTimeout: TimeInterval = 150

    /// Slims a simulator, keeping `except` categories on. A booted one is rebooted slim (about 20 s),
    /// unless `noReboot`, which stops the daemons in the running session. With `preserveBootState` a
    /// shut-down one only gets its overrides written and stays shut down: its next boot comes up slim.
    public func on(_ udid: String, except: [String] = [], noReboot: Bool = false, preserveBootState: Bool = false) async throws {
        var a = ["on", udid]
        if !except.isEmpty { a += ["--except", except.joined(separator: ",")] }
        if noReboot { a.append("--no-reboot") }
        if preserveBootState { a.append("--preserve-boot-state") }
        try await plain(a, timeout: Self.profileTimeout)
    }

    /// Back to stock. A booted simulator reboots; with `preserveBootState` a shut-down one stays down.
    public func off(_ udid: String, preserveBootState: Bool = false) async throws {
        try await plain(["off", udid] + (preserveBootState ? ["--preserve-boot-state"] : []), timeout: Self.profileTimeout)
    }

    // Disk

    /// `disk-plan <udid> --json`: what each cleanup category would free. Read-only.
    public func diskPlan(_ udid: String) async throws -> SimDiskPlan {
        try Self.decode(SimDiskPlan.self, try await json(["disk-plan", udid], timeout: 120), "disk-plan")
    }

    /// `disk-clean --categories ... --confirm <udid> --json`: permanently deletes those files. simslim shuts a
    /// booted simulator down first, so callers only pass shut-down ones.
    public func diskClean(_ udid: String, categories: [String]) async throws -> SimDiskCleanResult {
        guard !categories.isEmpty else { throw AppDevError.invalid("no disk categories to clean") }
        return try Self.decode(SimDiskCleanResult.self, try await json(["disk-clean", "--categories", categories.joined(separator: ","),
                                                                         "--confirm", udid], timeout: 600), "disk-clean")
    }
}

// MARK: Disk cleanup (simslim disk_cleanup.go)

/// One category of `disk-plan`.
public struct SimDiskCategory: Sendable, Codable, Hashable {
    public var id: String
    public var name: String
    public var downside: String?
    public var risk: String?
    public var defaultSelected: Bool?
    public var canClean: Bool?
    public var bytes: Int64
    public init(id: String, name: String, bytes: Int64, canClean: Bool? = true) {
        self.id = id; self.name = name; self.bytes = bytes; self.canClean = canClean
    }
}

/// `simslim disk-plan <udid> --json`.
public struct SimDiskPlan: Sendable, Codable, Hashable {
    public var udid: String
    public var totalBytes: Int64
    public var cleanableBytes: Int64?
    public var categories: [SimDiskCategory]
    public init(udid: String, totalBytes: Int64, categories: [SimDiskCategory]) {
        self.udid = udid; self.totalBytes = totalBytes; self.categories = categories
    }

    /// Categories JoinerCode cleans: caches, logs and temporary files. Language data comes back on demand
    /// but is left to the owner in simslim itself; Siri assets can't be cleaned.
    public static let safeCategories = ["caches", "logs", "temporary"]

    public var safeBytes: Int64 {
        categories.filter { Self.safeCategories.contains($0.id) && $0.canClean != false }.reduce(0) { $0 + $1.bytes }
    }
}

/// `simslim disk-clean ... --json`.
public struct SimDiskCleanResult: Sendable, Codable, Hashable {
    public var udid: String
    public var categoryIds: [String]?
    public var beforeBytes: Int64?
    public var afterBytes: Int64?
    public var reclaimedBytes: Int64
    public var wasBooted: Bool?
}

// MARK: Setup from status and from the offline store

extension SimSlimCatalog {
    /// Every daemon label simslim manages.
    public var managedLabels: Set<String> { Set(categories.flatMap(\.labels)) }

    /// Mode and kept categories from `status --dropped` (a booted simulator).
    public func setup(from status: SimSlimStatus) -> SimSetup {
        guard status.managedDisabled > 0 else { return SimSetup(mode: .stock, kept: categoryIDs) }
        return SimSetup(mode: .slim, kept: keptCategories(dropped: status.dropped ?? []))
    }

    /// Mode and kept categories from the labels a simulator's launchd store disables.
    public func setup(disabledLabels: Set<String>) -> SimSetup {
        let off = disabledLabels.intersection(managedLabels)
        guard !off.isEmpty else { return SimSetup(mode: .stock, kept: categoryIDs) }
        return SimSetup(mode: .slim, kept: categories.filter { Set($0.labels).isDisjoint(with: off) }.map(\.id))
    }
}

extension SimSlim {
    /// The labels a shut-down simulator's next boot will start disabled, read from the store `launchd_sim`
    /// reads (`/private/var/tmp/com.apple.CoreSimulator.SimDevice.<udid>/disabled.plist`). simslim writes
    /// it; it is an undocumented CoreSimulator detail, so this is only a hint. Nil when unreadable.
    public static func offlineDisabledLabels(udid: String, directory: String = "/private/var/tmp") -> Set<String>? {
        guard udid.range(of: "^[0-9A-Fa-f-]{36}$", options: .regularExpression) != nil else { return nil }
        let path = directory + "/com.apple.CoreSimulator.SimDevice.\(udid)/disabled.plist"
        guard let data = FileManager.default.contents(atPath: path) else { return [] }   // no store yet: stock
        return parseDisabledStore(data)
    }

    /// Keys set to true in a launchd disabled.plist.
    public static func parseDisabledStore(_ data: Data) -> Set<String>? {
        guard let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return nil }
        return Set(dict.compactMap { k, v in (v as? Bool) == true ? k : nil })
    }
}
