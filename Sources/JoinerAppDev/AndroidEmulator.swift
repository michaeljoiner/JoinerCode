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

public actor AndroidEmulator {
    public nonisolated let runner: any CommandRunner
    public nonisolated let gate: any DeviceGate
    public nonisolated let adb: Adb
    public nonisolated let sdkPath: String
    private var running: [String: (info: RunningEmulator, handle: (any RunningCommand)?)] = [:]

    public init(runner: any CommandRunner = ProcessRunner(), gate: any DeviceGate, sdkPath: String? = nil) {
        self.runner = runner; self.gate = gate; self.adb = Adb(runner: runner)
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

    /// Ports claimed by starts that have not shown up in `adb devices` yet.
    private var reservedPorts: Set<Int> = []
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
        if let r = running[avd] { return r.info }
        guard await gate.acquire(platform: .android, id: "avd:" + avd, name: avd) else {
            throw AppDevError.leaseDenied(id: avd)
        }
        var reserved: Int?
        do {
            let devices = try await adb.devices().filter(\.isEmulator)
            for d in devices {
                guard let port = Int(d.serial.dropFirst(9)), await avdName(of: d.serial) == avd else { continue }
                if let r = running[avd] { return r.info }
                let info = RunningEmulator(avd: avd, serial: d.serial, port: port)
                running[avd] = (info, nil)
                do { try await adb.waitForBoot(info.serial, timeout: options.bootTimeout) }
                catch { running[avd] = nil; throw error }
                return info
            }
            let used = Set(devices.compactMap { Int($0.serial.dropFirst(9)) })
                .union(running.values.map(\.info.port)).union(reservedPorts)
            guard let port = stride(from: 5554, through: 5584, by: 2).first(where: { !used.contains($0) }) else {
                throw AppDevError.invalid("no free emulator port")
            }
            // No suspension point between choosing the port and claiming it.
            reservedPorts.insert(port); reserved = port
            let args = options.arguments(avd: avd, port: port)
            let handle = try await runner.start(CommandSpec(emulatorBinary, args, timeout: nil))
            let info = RunningEmulator(avd: avd, serial: "emulator-\(port)", port: port)
            running[avd] = (info, handle)
            reservedPorts.remove(port); reserved = nil
            do { try await adb.waitForBoot(info.serial, timeout: options.bootTimeout) }
            catch { handle.terminate(); running[avd] = nil; throw error }
            return info
        } catch {
            if let reserved { reservedPorts.remove(reserved) }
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
            running[avd] = nil
        }
        await gate.release(id: "avd:" + avd)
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
