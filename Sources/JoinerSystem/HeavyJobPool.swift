import Foundation
import JoinerProtocol

/// The shared build pool: how much a heavy job weighs, what memory it is given, and whether one more
/// fits beside the jobs already running.
///
/// Measured on this Mac (24 GB M4 mini, Nov 13 to 15): 75% of gated commands ended within 20 s (a no-op
/// `swift build --target` took 2 s and 0.2 GB of compiler memory), while a few announced holds of app
/// builds plus simulator UI tests ran 30 to 160 min. One slot made a 5 s typecheck wait 20 to 30 min.
/// The pool lets a light or standard job run beside another while memory has room, keeps the
/// exclusive kinds alone, and stops adding jobs at any sign of memory pressure.
public enum HeavyJobPool {
    /// Memory set aside per weight until a job like it has been measured (`estimate(peaks:weight:)`).
    /// Estimates by kind (SwiftPM target build or filtered test of a small package about 1 to 2 GB at
    /// peak; an xcodebuild app build about 3 to 5 GB).
    public static func reservedBytes(_ w: HeavyJobWeight) -> UInt64 {
        switch w {
        case .light: return 2 * gib
        case .standard: return 4 * gib
        case .exclusive: return 8 * gib
        }
    }

    static let gib: UInt64 = 1_073_741_824

    /// Learned peaks are padded by this much: a run can peak higher than the ones measured, and a
    /// sample every few seconds can miss the top of a short spike.
    public static let peakMargin = 1.25
    /// No job is expected to take less than this, however small its measured peaks.
    public static let smallestEstimate: UInt64 = 512 * 1_048_576

    /// A standard announced slot (heavy_job_begin) not measured yet. Less than a gated standard command's
    /// 4 GB: a slot's own memory is measured from its session's heavy processes as soon as they run, a
    /// simulator it boots is counted by the device budget, and a second job never starts under elevated
    /// pressure or while swap grows, so an estimate that is low shows up as one of those and stops the
    /// next start rather than piling more on.
    public static let announcedStandardBytes: UInt64 = 3 * gib

    /// What a job is expected to take at its peak: the largest of the peaks measured for runs like it,
    /// with `peakMargin`, once there are any; the flat figure for its weight until then.
    public static func estimate(peaks: [UInt64], weight: HeavyJobWeight, announced: Bool = false) -> UInt64 {
        guard let top = peaks.max(), top > 0 else {
            return announced && weight == .standard ? announcedStandardBytes : reservedBytes(weight)
        }
        return max(smallestEstimate, UInt64((Double(top) * peakMargin).rounded(.up)))
    }

    /// A light job expected to end within this long may ride along past a full pool (one at a time).
    public static let rideAlongSeconds: TimeInterval = 60

    /// Short enough to ride along: expected to end within `rideAlongSeconds` (its own estimate, else
    /// the median of past runs like it), or a typecheck or parse with no estimate yet.
    public static func isQuick(kind: HeavyJobKind, command: String, expected: TimeInterval?) -> Bool {
        if let expected { return expected <= rideAlongSeconds }
        guard kind == .swiftBuild else { return false }
        return command.contains(" -typecheck") || command.contains(" -parse")
    }

    /// The weight of a gated command or an announced job. Announced jobs (heavy_job_begin) say what
    /// they are only in a label: standard unless the label names an exclusive kind.
    public static func weight(kind: HeavyJobKind, command: String, announced: Bool) -> HeavyJobWeight {
        if announced { return labelWeight(command) }
        switch kind {
        case .archive, .gradle, .ffmpeg, .mlInference: return .exclusive
        case .xcodebuild, .other: return .standard
        case .swiftBuild:
            let words = Set(command.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).map(String.init))
            if words.contains("--target") || words.contains("--filter") || words.contains("--product")
                || words.contains("-typecheck") || words.contains("-parse") { return .light }
            if words.contains("swiftc") || words.contains("swift-frontend") { return .light }
            return .standard
        }
    }

    /// Words in a heavy_job_begin label that mean the job should run alone.
    /// A UI test run on a simulator is not one of them: the simulator's memory is counted by the device
    /// budget, so the job reserves only its own build and test cost.
    static let exclusiveWords = ["archive", "gradle", "ffmpeg", "4k", "blender", "render", "mlx", "whisper", "llama",
                                 "export", "emulator", "stock sim"]

    /// The label words that name a job the owner always runs alone, whatever weight an agent asks for. The
    /// rest of `exclusiveWords` are a guess ("fix the render loop") that an explicit weight can correct.
    static let alwaysExclusiveWords = ["archive", "gradle", "ffmpeg", "4k", "mlx", "whisper", "llama"]

    /// The weight that counts: what the agent asked for (`given`), except that it can't ask for less than
    /// running alone for an archive, Gradle, ffmpeg or a local model.
    public static func weight(kind: HeavyJobKind, command: String, announced: Bool, given: HeavyJobWeight?) -> HeavyJobWeight {
        let own = weight(kind: kind, command: command, announced: announced)
        guard let given, given != own else { return own }
        guard own == .exclusive else { return given }
        let l = command.lowercased()
        return !announced || alwaysExclusiveWords.contains { l.contains($0) } ? .exclusive : given
    }

    static func labelWeight(_ label: String) -> HeavyJobWeight {
        let l = label.lowercased()
        return exclusiveWords.contains { l.contains($0) } ? .exclusive : .standard
    }

    /// Why a job can't start now, in plain words for agents and the app.
    public enum Block: Sendable, Equatable {
        /// Strict mode or a full pool.
        case full(running: Int, limit: Int)
        /// An exclusive job runs; nothing goes beside it.
        case exclusiveRunning(String)
        /// This job is exclusive and waits for the pool to empty.
        case waitsForIdle(running: Int)
        /// A job that runs alone waits for the pool to empty; nothing new starts before it.
        case exclusiveNext(String)
        /// Not enough memory left for what the job is given. `freeBytes` is the room under the hold line
        /// (`holdAt` of the Mac's memory) after what running jobs and booting devices will still take.
        case memory(neededBytes: UInt64, freeBytes: UInt64, holdAt: Double = 0.85)
        /// Memory pressure or swap growth: no job goes beside another.
        case pressure(String)

        /// The kind of wait, without its numbers (they change every second).
        var key: String {
            switch self {
            case .full: "full"
            case .exclusiveRunning(let what): "beside:" + what
            case .waitsForIdle: "idle"
            case .exclusiveNext(let what): "next:" + what
            case .memory: "memory"
            case .pressure(let why): "pressure:" + why
            }
        }

        public var reason: String {
            switch self {
            case .full(let n, let limit):
                return limit == 1 ? "Waiting for the running job to end (one at a time)"
                    : "The pool is full (\(n) of \(limit) running)"
            case .exclusiveRunning(let what): return "An exclusive job is running (\(what)); nothing runs beside it"
            case .waitsForIdle(let n): return "Runs alone: waiting for \(n == 1 ? "the running job" : "\(n) running jobs") to end"
            case .exclusiveNext(let what): return "\(what) runs alone and goes first"
            case .memory(let need, let free, let holdAt):
                return "Waiting for memory: needs about \(gbText(need)) GB, \(gbText(free)) GB free "
                    + "(keeping \(Int(((1 - holdAt) * 100).rounded()))% of memory spare)"
            case .pressure(let why): return "\(why); no second job until it eases"
            }
        }
    }

    /// One job already in the pool.
    public struct Member: Sendable, Equatable {
        public var weight: HeavyJobWeight
        public var label: String
        public var rodeAlong: Bool
        /// What it is expected to take at its peak (`estimate(peaks:weight:)`).
        public var expectedBytes: UInt64
        /// What its processes take now (physical footprint of their trees), nil when they can't be seen.
        /// That much is already in `Resources.usedBytes`.
        public var measuredBytes: UInt64?
        public init(weight: HeavyJobWeight, label: String, rodeAlong: Bool = false,
                    expectedBytes: UInt64? = nil, measuredBytes: UInt64? = nil) {
            self.weight = weight; self.label = label; self.rodeAlong = rodeAlong
            self.expectedBytes = expectedBytes ?? HeavyJobPool.reservedBytes(weight)
            self.measuredBytes = measuredBytes
        }

        /// The part of its expected peak not in used memory yet: all of it while its processes can't be
        /// seen, none once they take as much as expected.
        public var unseenBytes: UInt64 {
            let now = measuredBytes ?? 0
            return expectedBytes > now ? expectedBytes - now : 0
        }
    }

    /// The memory and pressure a decision is made against.
    public struct Resources: Sendable, Equatable {
        public var totalBytes: UInt64
        public var usedBytes: UInt64
        public var pressure: MemoryPressure
        /// Swap grew by at least a quarter of the hold threshold in the last two minutes.
        public var swapGrowing: Bool
        /// Devices leased but not measured yet (booting): what they are expected to use, not yet in `usedBytes`.
        public var pendingDeviceBytes: UInt64
        public init(totalBytes: UInt64, usedBytes: UInt64, pressure: MemoryPressure, swapGrowing: Bool, pendingDeviceBytes: UInt64 = 0) {
            self.totalBytes = totalBytes; self.usedBytes = usedBytes; self.pressure = pressure; self.swapGrowing = swapGrowing
            self.pendingDeviceBytes = pendingDeviceBytes
        }

        /// Memory left under the hold line, less what booting devices and running jobs (`reserved`: the
        /// part of their expected peaks not in `usedBytes` yet) will still take. Jobs and devices share it.
        public func free(holdAt: Double, reserved: UInt64) -> UInt64 {
            let line = UInt64(Double(totalBytes) * holdAt)
            let taken = usedBytes + pendingDeviceBytes + reserved
            return line > taken ? line - taken : 0
        }
    }

    /// What `running` will still add to used memory: each job's expected peak less what it takes now.
    /// A job's memory is counted once: what it already uses is in `Resources.usedBytes`.
    public static func reserved(_ running: [Member]) -> UInt64 { running.map(\.unseenBytes).reduce(0, +) }

    /// Whether a job of `weight` may start now beside `running`. The resource verdict (RAM, pressure,
    /// disk, heat) is checked separately and holds every start. Returns nil when it may start, and whether
    /// it starts as a ride-along. `quick`: expected to end within `rideAlongSeconds`.
    /// - The first job always starts (a job never waits for room it can't get with the Mac idle).
    /// - Strict mode: one at a time. Legacy (no mode): a plain count.
    /// - Shared: nothing beside an exclusive job, an exclusive job only alone; a second job only with
    ///   pressure normal and swap not growing, and only while memory under the hold line has room for its
    ///   expected peak (`need`, the flat figure for its weight when nil) plus what the running jobs are
    ///   expected to take beyond what they use now.
    /// Swap that is nearly full is not a guard of its own: macOS adds swap files on demand, so a full one
    /// only means the next file isn't made yet; swap that grows is what holds.
    public static func decide(weight: HeavyJobWeight, quick: Bool, running: [Member], others: Int,
                              policy: AdmissionPolicy, resources r: Resources, need: UInt64? = nil) -> (block: Block?, rideAlong: Bool) {
        let n = running.count + others
        if n == 0 { return (nil, false) }
        let limit = policy.heavyJobLimit
        guard policy.heavyJobMode == .shared else {
            return n >= limit ? (.full(running: n, limit: limit), false) : (nil, false)
        }
        if let ex = running.first(where: { $0.weight == .exclusive }) { return (.exclusiveRunning(ex.label), false) }
        if weight == .exclusive { return (.waitsForIdle(running: n), false) }
        var rideAlong = false
        if n >= limit {
            // One short light job may go beside a full pool, never two.
            guard weight == .light, quick, n == limit, !running.contains(where: \.rodeAlong) else {
                return (.full(running: n, limit: limit), false)
            }
            rideAlong = true
        }
        if r.pressure != .normal { return (.pressure("Memory pressure is \(r.pressure == .critical ? "critical" : "elevated")"), false) }
        if r.swapGrowing { return (.pressure("Swap is growing"), false) }
        let free = r.free(holdAt: policy.holdAtMemoryUsedFraction, reserved: reserved(running))
        let needed = need ?? reservedBytes(weight)
        if free < needed { return (.memory(neededBytes: needed, freeBytes: free, holdAt: policy.holdAtMemoryUsedFraction), false) }
        return (nil, rideAlong)
    }

    static func gbText(_ bytes: UInt64) -> String {
        let g = Double(bytes) / Double(gib)
        return g == g.rounded() ? String(Int(g)) : String(format: "%.1f", g)
    }
}
