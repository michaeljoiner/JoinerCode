import Testing
import Foundation
import JoinerProtocol
import JoinerAppDev
@testable import JoinerIntegration

/// The heavy-job gate's offer of a free build Mac. Uses a service of its own (never the daemon's global
/// one, which other gate tests would then see) over `LoopbackTransport`.
@Suite struct BuildHostOfferTests {
    static func service(enabled: Bool = true) throws -> BuildHostService {
        let support = FileManager.default.temporaryDirectory.appending(path: "bho-\(UUID().uuidString.prefix(8))")
        let remote = FileManager.default.temporaryDirectory.appending(path: "bhr-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        try BuildHostsFile(hosts: [BuildHost(name: "loop", hostname: "localhost", enabled: enabled,
                                             remoteRoot: remote.resolvingSymlinksInPath().path)])
            .write(to: BuildHostsFile.url(supportRoot: support))
        return BuildHostService(supportRoot: support, transport: LoopbackTransport(), localXcode: { (nil, nil) })
    }

    @Test func offersOnceThenTheRerunWaitsHere() async throws {
        let s = try Self.service()
        let session = "offer-\(UUID().uuidString)"
        let first = await BuildHosts.offer(command: "swift build --target App", kind: .swiftBuild, session: session,
                                           why: "The build slot on this Mac is busy, so this did not run.", service: s)
        let text = try #require(first)
        #expect(text.hasPrefix("The build slot on this Mac is busy"))
        #expect(text.contains(#""$JOINER_CLI" remote run --host loop -- 'swift build --target App'"#))
        #expect(text.contains("run the same command again"))
        let again = await BuildHosts.offer(command: "swift build --target App", kind: .swiftBuild, session: session, why: "", service: s)
        #expect(again == nil)
    }

    @Test func noOfferForLocalOnlyWorkOrWithoutAnEnabledHost() async throws {
        let s = try Self.service()
        let session = "offer-\(UUID().uuidString)"
        #expect(await BuildHosts.offer(command: "xcodebuild -scheme App archive", kind: .archive, session: session, why: "", service: s) == nil)
        #expect(await BuildHosts.offer(command: "./gradlew installDebug", kind: .gradle, session: session, why: "", service: s) == nil)
        #expect(await BuildHosts.offer(command: "xcodebuild -allowProvisioningUpdates build", kind: .xcodebuild, session: session, why: "", service: s) == nil)
        let off = try Self.service(enabled: false)
        #expect(!BuildHosts.mayOffer(.swiftBuild, service: off))
        #expect(await BuildHosts.offer(command: "swift build", kind: .swiftBuild, session: session, why: "", service: off) == nil)
        #expect(!BuildHosts.mayOffer(.swiftBuild, service: nil))
    }

    /// Two agents asking at once: the second must not be sent to the computer the first was just given.
    @Test func anOfferedComputerReadsBusyUntilItsJobStarts() async throws {
        let s = try Self.service()
        let first = await BuildHosts.offer(command: "swift build", kind: .swiftBuild, session: "a-\(UUID().uuidString)",
                                           why: "Busy here.", service: s)
        #expect(first != nil)
        let second = await BuildHosts.offer(command: "swift build", kind: .swiftBuild, session: "b-\(UUID().uuidString)",
                                            why: "Busy here.", service: s)
        #expect(second == nil)
        let h = await s.health(of: try #require(s.hosts().first))
        #expect(h.busyWith == "a job just sent there" && !h.idle)
        await s.reserve("loop", seconds: -1)
        #expect(await s.health(of: try #require(s.hosts().first)).idle)
    }
}

/// Two build computers that answer the health probe from a file: a strong Windows PC and a Mac.
private struct CannedHosts: BuildHostTransport {
    let dir: URL
    func shellArgv(_ host: BuildHost, commandLine: String) throws -> [String] { ["/bin/cat", dir.appending(path: host.name).path] }
    func rsyncTarget(_ host: BuildHost, absolutePath: String) throws -> (options: [String], spec: String) { ([], absolutePath) }
}

/// The offer names a computer that can run the command, not the strongest one there is.
struct BuildHostMatchTests {
    static func service() throws -> BuildHostService {
        let dir = FileManager.default.temporaryDirectory.appending(path: "bhm-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("""
        @@home
        C:\\Users\\me
        @@lock
        @@os
        windows
        10.0.26100
        @@cpu
        count=32
        loadpct=1
        @@mem
        MemTotal: 67108864 kB
        MemAvailable: 60000000 kB
        @@df
        free_bytes=2147483648000
        @@tools
        cargo=cargo 1.84.0
        @@end
        """.utf8).write(to: dir.appending(path: "pc"))
        try Data("""
        @@home
        /Users/me
        @@lock
        @@xcode
        Xcode 27.1
        Build version 27A9275
        @@mem
        The system has 8589934592 (524288 pages with a page size of 16384).
        System-wide memory free percentage: 63%
        @@df
        Filesystem    1024-blocks     Used Available Capacity iused     ifree %iused  Mounted on
        /dev/disk3s5    239362496 98765432 120000000    46% 1234567 1200000000    0%   /System/Volumes/Data
        @@end
        """.utf8).write(to: dir.appending(path: "mini"))
        try BuildHostsFile(hosts: [BuildHost(name: "pc", hostname: "pc.local", enabled: true, os: "windows"),
                                   BuildHost(name: "mini", hostname: "mini.local", enabled: true, os: "mac")])
            .write(to: BuildHostsFile.url(supportRoot: dir))
        return BuildHostService(supportRoot: dir, transport: CannedHosts(dir: dir), localXcode: { ("27.1", "27A9275") })
    }

    @Test func anXcodeBuildIsOfferedTheMacAndCargoTheStrongerPC() async throws {
        let s = try Self.service()
        #expect(await s.freeHost()?.host.name == "pc", "the PC is the stronger one")
        let x = await BuildHosts.offer(command: "xcodebuild build -scheme App", kind: .xcodebuild, session: "m-\(UUID().uuidString)",
                                       why: "Busy here.", service: s)
        #expect(x?.contains("--host mini") == true)
        let c = await BuildHosts.offer(command: "cargo build", kind: .other, session: "c-\(UUID().uuidString)", why: "Busy here.", service: s)
        #expect(c?.contains("--host pc") == true)
    }

    /// heavy_job_begin only has a label, so it names the Mac, which can take any of them.
    @Test func aQueuedSlotIsPointedAtTheMac() async throws {
        #expect(await BuildHosts.queuedNote(service: try Self.service())?.contains("mini") == true)
    }
}

/// Every agent's instructions name the build computers, so agents without the build hook use them too.
struct BuildHostHintTests {
    private let mini = BuildHost(name: "mini", hostname: "mini.local", enabled: true, os: "mac")

    @Test func namesTheBuildComputerUnlessTheProjectBuildsHere() {
        var p = Project(name: "App", kind: .ios, rootPath: "/x")
        let hint = HarnessSessionLauncher.buildHostHint(project: p, hosts: [mini])
        #expect(hint.contains("mini (Mac)") && hint.contains("remote run --host mini") && hint.contains("whenever it is free"))
        p.buildRouting = BuildRouting(mode: .local)
        #expect(HarnessSessionLauncher.buildHostHint(project: p, hosts: [mini]).isEmpty)
        p.buildRouting = nil
        var off = mini; off.enabled = false
        #expect(HarnessSessionLauncher.buildHostHint(project: p, hosts: [off]).isEmpty)
        p.buildRouting = BuildRouting(mode: .always, host: "other")
        #expect(HarnessSessionLauncher.buildHostHint(project: p, hosts: [mini]).isEmpty)
    }

    @Test func withSeveralComputersJoinerCodePicks() {
        let air = BuildHost(name: "15", hostname: "air.local", enabled: true, os: "mac")
        var p = Project(name: "App", kind: .ios, rootPath: "/x")
        let hint = HarnessSessionLauncher.buildHostHint(project: p, hosts: [mini, air])
        #expect(hint.contains("mini (Mac), 15 (Mac)") && hint.contains("remote run -- '<command>'") && !hint.contains("remote run --host"))
        #expect(hint.contains("picks whichever is free"))
        p.buildRouting = BuildRouting(mode: .prefer, host: "15")
        #expect(HarnessSessionLauncher.buildHostHint(project: p, hosts: [mini, air]).contains("remote run --host 15"))
    }
}
