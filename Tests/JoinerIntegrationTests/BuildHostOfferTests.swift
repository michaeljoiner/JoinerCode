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
        #expect(await BuildHosts.offer(command: "./gradlew assembleDebug", kind: .gradle, session: session, why: "", service: s) == nil)
        #expect(await BuildHosts.offer(command: "xcodebuild -allowProvisioningUpdates build", kind: .xcodebuild, session: session, why: "", service: s) == nil)
        let off = try Self.service(enabled: false)
        #expect(!BuildHosts.mayOffer(.swiftBuild, service: off))
        #expect(await BuildHosts.offer(command: "swift build", kind: .swiftBuild, session: session, why: "", service: off) == nil)
        #expect(!BuildHosts.mayOffer(.swiftBuild, service: nil))
    }
}
