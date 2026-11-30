import Foundation

// Slim however a simulator boots. Agents boot simulators through sim_boot, but also through their own
// scripts (`xcrun simctl boot`), `xcodebuild test -destination` and Xcode. JoinerCode notices each boot
// from CoreSimulator's device set (kernel events, no polling) and from the admission refresh, works out
// whose simulator it is, and slims a stock one in place (`simslim on --no-reboot`, about 7 s). simslim
// stores the overrides in the device's launchd store, so every later boot, by any route, starts slim.

/// A simulator first seen booted, with who held the build slot then (a script inside `joiner heavy`,
/// an xcodebuild test): the likely owner of a boot that no tool call made.
public struct SimBootSighting: Sendable, Hashable {
    public var udid: String
    public var name: String
    public var slotSessions: [String]
    public init(udid: String, name: String, slotSessions: [String] = []) {
        self.udid = udid; self.name = name; self.slotSessions = slotSessions
    }
}

/// Turns looks at the booted simulators into boot and shutdown events. A boot seen while heavy work runs
/// waits until it ends: `--no-reboot` leaves apps running but stops services under them (wallpaper and
/// widgets under a store capture, push or StoreKit under a test), which could break the run.
public struct SimBootTracker: Sendable {
    public private(set) var booted: [String: String] = [:]
    public private(set) var waiting: [String: SimBootSighting] = [:]
    private var seeded = false

    public struct Change: Sendable, Equatable {
        public var ready: [SimBootSighting]
        public var shutDown: [String]
        public var isEmpty: Bool { ready.isEmpty && shutDown.isEmpty }
    }

    public init() {}

    /// A fresh look at the booted simulators (udid to name). The first look counts every booted one as new;
    /// shutdowns are reported only after that.
    public mutating func observe(booted now: [String: String], busy: Bool, slotSessions: [String]) -> Change {
        let gone = booted.keys.filter { now[$0] == nil }.sorted()
        for (udid, name) in now where booted[udid] == nil {
            waiting[udid] = SimBootSighting(udid: udid, name: name, slotSessions: slotSessions)
        }
        for udid in gone { waiting[udid] = nil }
        booted = now
        let shut = seeded ? gone : []
        seeded = true
        return Change(ready: busy ? [] : takeWaiting(), shutDown: shut)
    }

    /// Heavy work ended: the boots that waited for it.
    public mutating func idle() -> [SimBootSighting] { takeWaiting() }

    /// A boot that could not be handled now (simslim was already working on it): try again later.
    public mutating func retry(_ s: SimBootSighting) {
        if booted[s.udid] != nil { waiting[s.udid] = s }
    }

    private mutating func takeWaiting() -> [SimBootSighting] {
        let out = waiting.values.sorted { $0.udid < $1.udid }
        waiting = [:]
        return out
    }
}

/// Which project a simulator belongs to by its name: "Mow-Duo" and "Mow-iPadPro13" are Mow's, "Tennis-Sim"
/// is tennis's, "Relay Duo" is Relay's. Device words ("iPhone 18 Pro") belong to nobody.
public enum SimDeviceOwners {
    /// First words that name a device model, not a project.
    static let deviceWords: Set<String> = ["iphone", "ipad", "apple", "watch", "vision", "appletv", "tv", "sim", "simulator",
                                           "test", "new", "my", "clone"]

    static func norm(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)) }

    /// The device name's first word, normalized: "mow" for "Mow-iPadPro13", "relay" for "Relay Duo".
    public static func stem(_ name: String) -> String? {
        guard let first = name.split(whereSeparator: { $0 == "-" || $0 == " " || $0 == "_" || $0 == "." }).first else { return nil }
        let s = norm(String(first))
        return s.count >= 3 && !deviceWords.contains(s) ? s : nil
    }

    /// The project root a device named `deviceName` belongs to, among `roots`. An exact folder name wins
    /// ("Mow" over "Mow-cinematic"); a folder that starts or ends with the word ("PocketTuner" for
    /// "Tuner-Duo") counts when nothing matches exactly. Ties go to `preferred` roots (ones agents work
    /// in), then to app projects; still tied, or no match, is nil.
    public static func match(deviceName: String, roots: some Sequence<String>, preferred: Set<String> = [],
                             isAppProject: (String) -> Bool = SimDeviceOwners.isAppProject) -> String? {
        guard let stem = stem(deviceName) else { return nil }
        var best = 0
        var tied: [String] = []
        for root in Set(roots) {
            let base = norm((root as NSString).lastPathComponent)
            guard !base.isEmpty else { continue }
            let score = base == stem ? 2 : (stem.count >= 4 && (base.hasPrefix(stem) || base.hasSuffix(stem))) ? 1 : 0
            guard score > 0 else { continue }
            if score > best { best = score; tied = [root] } else if score == best { tied.append(root) }
        }
        if tied.count == 1 { return tied[0] }
        let pref = tied.filter(preferred.contains)
        if pref.count == 1 { return pref[0] }
        let apps = (pref.isEmpty ? tied : pref).filter(isAppProject)
        return apps.count == 1 ? apps[0] : nil
    }

    /// A folder with an Xcode project, workspace, XcodeGen spec or Swift package, at its top or one down.
    public static func isAppProject(_ root: String) -> Bool {
        let fm = FileManager.default
        func has(_ dir: String) -> Bool {
            ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).contains {
                $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") || $0 == "project.yml" || $0 == "Package.swift"
            }
        }
        if has(root) { return true }
        for sub in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).prefix(40) where !sub.hasPrefix(".") {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: root + "/" + sub, isDirectory: &isDir), isDir.boolValue, has(root + "/" + sub) { return true }
        }
        return false
    }

    /// Folders next to the given project roots: where the owner's other projects usually live.
    public static func siblings(of roots: some Sequence<String>) -> [String] {
        let parents = Set(roots.map { ($0 as NSString).deletingLastPathComponent }).filter { $0.count > 1 }
        var out: [String] = []
        for p in parents.sorted() {
            for item in ((try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []).sorted() where !item.hasPrefix(".") {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: p + "/" + item, isDirectory: &isDir), isDir.boolValue { out.append(p + "/" + item) }
            }
        }
        return out
    }
}

/// Watches CoreSimulator's device set: each device folder's `device.plist` is rewritten when it boots or
/// shuts down, and the set folder changes when a device is added or removed. Calls `onChange` once
/// events settle. Kernel events only (DispatchSource), so it costs nothing while nothing happens.
/// All state lives on `queue`.
public final class SimDeviceSetWatcher: @unchecked Sendable {
    public static let defaultRoot = NSHomeDirectory() + "/Library/Developer/CoreSimulator/Devices"

    private let root: String
    private let settle: DispatchTimeInterval
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "joiner.simslim.device-set", qos: .utility)
    private var sources: [String: any DispatchSourceFileSystemObject] = [:]
    private var pending: DispatchWorkItem?
    private var stopped = false

    public init(root: String = SimDeviceSetWatcher.defaultRoot, settle: DispatchTimeInterval = .milliseconds(1500),
                onChange: @escaping @Sendable () -> Void) {
        self.root = root; self.settle = settle; self.onChange = onChange
    }

    /// Starts watching. False when the device set folder can't be opened.
    @discardableResult
    public func start() -> Bool {
        queue.sync {
            stopped = false
            guard watch(root) else { return false }
            rescan()
            return true
        }
    }

    public func stop() {
        queue.sync {
            stopped = true
            pending?.cancel(); pending = nil
            for s in sources.values { s.cancel() }
            sources = [:]
        }
    }

    deinit { for s in sources.values { s.cancel() } }

    private func watch(_ path: String) -> Bool {
        guard sources[path] == nil else { return true }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return false }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
        src.setEventHandler { [weak self] in self?.changed(path) }
        src.setCancelHandler { close(fd) }
        sources[path] = src
        src.resume()
        return true
    }

    /// Device folders come and go with the set: watch new ones, drop removed ones.
    private func rescan() {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        let dirs = Set(items.filter { $0.range(of: "^[0-9A-Fa-f-]{36}$", options: .regularExpression) != nil }.map { root + "/" + $0 })
        for (path, src) in sources where path != root && !dirs.contains(path) { src.cancel(); sources[path] = nil }
        for d in dirs { _ = watch(d) }
    }

    private func changed(_ path: String) {
        guard !stopped else { return }
        if path == root { rescan() }
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pending = item
        queue.asyncAfter(deadline: .now() + settle, execute: item)
    }

    /// Paths being watched (tests).
    public var watchedPaths: [String] { queue.sync { sources.keys.sorted() } }
}
