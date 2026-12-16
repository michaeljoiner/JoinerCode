import Foundation

public struct AVDStart: Sendable {
    public var noSnapshotSave = false
    public var noBootAnim = true
    public var coldBoot = false
    public var headless = false
    public var extraArgs: [String] = []
    public var bootTimeout: TimeInterval = 300
    /// `-gpu` mode. Nil leaves the AVD's own setting.
    public var gpu: String? = "host"
    /// Guest RAM in MB (`-memory`). Nil leaves the AVD's own setting. 2048 keeps a 24 GB Mac comfortable.
    public var memoryMB: Int? = 2048
    /// Guest CPU cores (`-cores`). Nil leaves the AVD's own setting.
    public var cores: Int? = 2
    public init(noSnapshotSave: Bool = false, noBootAnim: Bool = true, coldBoot: Bool = false,
                headless: Bool = false, extraArgs: [String] = [], bootTimeout: TimeInterval = 300,
                gpu: String? = "host", memoryMB: Int? = 2048, cores: Int? = 2) {
        self.noSnapshotSave = noSnapshotSave; self.noBootAnim = noBootAnim; self.coldBoot = coldBoot
        self.headless = headless; self.extraArgs = extraArgs; self.bootTimeout = bootTimeout
        self.gpu = gpu; self.memoryMB = memoryMB; self.cores = cores
    }

    /// Quickboot (load and save the default snapshot) unless a clean boot is asked for.
    /// A clean boot (`coldBoot`) skips loading and also saving, so it leaves the saved snapshot alone.
    public func arguments(avd: String, port: Int) -> [String] {
        var args = ["-avd", avd, "-port", String(port)]
        if headless { args += ["-no-window", "-no-audio"] }
        if noBootAnim { args.append("-no-boot-anim") }
        if let gpu { args += ["-gpu", gpu] }
        if let memoryMB { args += ["-memory", String(memoryMB)] }
        if let cores { args += ["-cores", String(cores)] }
        if coldBoot { args += ["-no-snapshot-load", "-no-snapshot-save"] }
        else if noSnapshotSave { args.append("-no-snapshot-save") }
        return args + extraArgs
    }
}

public struct RunningEmulator: Sendable, Equatable {
    public var avd: String
    public var serial: String
    public var port: Int
}

/// Ports claimed by emulator starts that `adb devices` doesn't list yet. Each agent session has its own
/// `AndroidEmulator`, so they share one of these: otherwise two agents booting at once both take 5554.
public final class EmulatorPorts: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed: Set<Int> = []
    public init() {}

    /// The first free console port outside `used`, claimed until `release`.
    func claim(excluding used: Set<Int>) -> Int? {
        lock.withLock {
            guard let p = stride(from: 5554, through: 5584, by: 2).first(where: { !used.contains($0) && !claimed.contains($0) }) else { return nil }
            claimed.insert(p)
            return p
        }
    }
    func release(_ port: Int) { lock.withLock { _ = claimed.remove(port) } }
}

public actor AndroidEmulator {
    public nonisolated let runner: any CommandRunner
    public nonisolated let gate: any DeviceGate
    public nonisolated let adb: Adb
    public nonisolated let sdkPath: String
    private var running: [String: (info: RunningEmulator, handle: (any RunningCommand)?)] = [:]
    /// AVDs whose boot finished: only those are checked for having died since.
    private var booted: Set<String> = []
    private nonisolated let ports: EmulatorPorts

    public init(runner: any CommandRunner = ProcessRunner(), gate: any DeviceGate, sdkPath: String? = nil,
                ports: EmulatorPorts = EmulatorPorts()) {
        self.runner = runner; self.gate = gate; self.adb = Adb(runner: runner); self.ports = ports
        self.sdkPath = sdkPath ?? ProcessInfo.processInfo.environment["ANDROID_HOME"] ?? NSHomeDirectory() + "/Library/Android/sdk"
    }

    var emulatorBinary: String { sdkPath + "/emulator/emulator" }

    public func avds() async throws -> [String] {
        let r = try await runner.runChecked(CommandSpec(emulatorBinary, ["-list-avds"], timeout: 30))
        return Self.parseAVDList(r.out)
    }

    public nonisolated static func parseAVDList(_ s: String) -> [String] {
        s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("INFO") && !$0.hasPrefix("WARNING") && !$0.hasPrefix("ERROR") }
    }

    public func running(_ avd: String) -> RunningEmulator? { running[avd]?.info }
    public func allRunning() -> [RunningEmulator] { running.values.map(\.info) }

    /// How long `kill` gives the emulator process to save its quickboot snapshot and exit after `emu kill`.
    public var killGrace: TimeInterval = 20

    /// The AVD behind a running emulator serial (`adb emu avd name`), nil when it can't be read.
    func avdName(of serial: String) async -> String? {
        guard let r = try? await runner.run(adb.spec(serial, ["emu", "avd", "name"], timeout: 10)), r.exitCode == 0 else { return nil }
        return r.out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && $0 != "OK" && !$0.hasPrefix("KO") }
    }

    /// Acquires a lease, starts the emulator on a free even port, waits for sys.boot_completed.
    /// An emulator for this AVD that is already running (started before a daemon restart, say) is adopted
    /// instead of launching a second instance.
    public func start(avd: String, options: AVDStart = AVDStart()) async throws -> RunningEmulator {
        if let r = running[avd] {
            guard await hasDied(avd, r.info.serial) else { return r.info }
            // It crashed or was closed from outside: forget it and start again.
            if running[avd]?.info == r.info {
                r.handle?.terminate()
                running[avd] = nil; booted.remove(avd)
            }
        }
        guard await gate.acquire(platform: .android, id: "avd:" + avd, name: avd) else {
            throw AppDevError.leaseDenied(id: avd)
        }
        var reserved: Int?
        do {
            let devices = try await adb.devices().filter(\.isAVD)
            for d in devices {
                guard let port = Int(d.serial.dropFirst(9)), await avdName(of: d.serial) == avd else { continue }
                if let r = running[avd] { return r.info }
                let info = RunningEmulator(avd: avd, serial: d.serial, port: port)
                running[avd] = (info, nil)
                do { try await adb.waitForBoot(info.serial, timeout: options.bootTimeout) }
                catch { running[avd] = nil; throw error }
                booted.insert(avd)
                return info
            }
            let used = Set(devices.compactMap { Int($0.serial.dropFirst(9)) })
                .union(running.values.map(\.info.port))
            guard let port = ports.claim(excluding: used) else { throw AppDevError.invalid("no free emulator port") }
            reserved = port   // held until the boot ends, when adb lists it for everyone
            let args = options.arguments(avd: avd, port: port)
            let handle = try await runner.start(CommandSpec(emulatorBinary, args, timeout: nil))
            let info = RunningEmulator(avd: avd, serial: "emulator-\(port)", port: port)
            running[avd] = (info, handle)
            do { try await adb.waitForBoot(info.serial, timeout: options.bootTimeout) }
            catch { handle.terminate(); running[avd] = nil; throw error }
            booted.insert(avd)
            ports.release(port); reserved = nil
            return info
        } catch {
            if let reserved { ports.release(reserved) }
            await gate.release(id: "avd:" + avd)
            throw error
        }
    }

    /// `emu kill` lets the emulator save its snapshot and quit; the process is terminated only
    /// after it exited or `killGrace` seconds passed.
    public func kill(avd: String) async throws {
        if let r = running[avd] {
            _ = try? await runner.run(adb.spec(r.info.serial, ["emu", "kill"], timeout: 15))
            if let handle = r.handle {
                _ = await Self.exits(handle, within: killGrace)
                handle.terminate()   // a no-op when it already exited
            } else {
                await waitUntilGone(serial: r.info.serial, within: killGrace)
            }
            running[avd] = nil; booted.remove(avd)
        }
        await gate.release(id: "avd:" + avd)
    }

    /// True when a booted emulator is gone from `adb devices`. One still booting, or an adb that doesn't
    /// answer, counts as alive.
    private func hasDied(_ avd: String, _ serial: String) async -> Bool {
        guard booted.contains(avd), let now = try? await adb.devices() else { return false }
        return !now.contains { $0.serial == serial }
    }

    /// The Android API level of an AVD's system image (`image.sysdir.1=system-images/android-26/...`), nil
    /// when it can't be read.
    public nonisolated static func apiLevel(avd: String, home: String? = nil) -> Int? {
        let dir = home ?? ProcessInfo.processInfo.environment["ANDROID_AVD_HOME"] ?? NSHomeDirectory() + "/.android/avd"
        return (try? String(contentsOfFile: "\(dir)/\(avd).avd/config.ini", encoding: .utf8)).flatMap(apiLevel(config:))
    }

    nonisolated static func apiLevel(config: String) -> Int? {
        guard let line = config.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("image.sysdir.1") }),
              let r = line.range(of: "/android-") else { return nil }
        return Int(line[r.upperBound...].prefix { $0.isNumber })
    }

    /// True when the process exited before the timeout.
    static func exits(_ handle: any RunningCommand, within timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(c)
            Task { _ = await handle.wait(); once.resume(true) }
            Task { try? await Task.sleep(for: .seconds(timeout)); once.resume(false) }
        }
    }

    /// For an adopted emulator (no process handle): waits for it to leave `adb devices`.
    private func waitUntilGone(serial: String, within timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let now = (try? await adb.devices()) ?? []
            if !now.contains(where: { $0.serial == serial }) { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    init(_ c: CheckedContinuation<Bool, Never>) { continuation = c }
    func resume(_ value: Bool) {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume(returning: value)
    }
}
