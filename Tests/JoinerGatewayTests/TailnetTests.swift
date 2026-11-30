import Testing
import Foundation
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit
@testable import JoinerGateway

final class FakeTailnet: TailnetNode, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: RemoteNetworkStatus
    private var onStatus: (@Sendable (RemoteNetworkStatus) -> Void)?
    init(_ s: RemoteNetworkStatus) { _status = s }
    var status: RemoteNetworkStatus { lock.withLock { _status } }
    func start(port: UInt16, onStatus: @escaping @Sendable (RemoteNetworkStatus) -> Void,
               onConnection: @escaping @Sendable (any ByteStream) -> Void) {
        lock.withLock { self.onStatus = onStatus }
        onStatus(status)
    }
    func stop() {}
    func change(_ s: RemoteNetworkStatus) { lock.withLock { _status = s }; onStatus?(s) }
}

@Suite struct TailnetParsingTests {
    @Test func busLines() {
        #expect(TailnetParsing.busEvent(Data(#"{"State":2}"#.utf8))?.state == 2)
        let e = TailnetParsing.busEvent(Data(#"{"BrowseToURL":"https://login.example/a/b"}"#.utf8))
        #expect(e?.browseURL == "https://login.example/a/b")
        #expect(TailnetParsing.busEvent(Data(#"{"ErrMessage":"boom"}"#.utf8))?.error == "boom")
        #expect(TailnetParsing.busEvent(Data("not json".utf8)) == nil)
    }

    @Test func trackerWalksThroughLoginToRunning() {
        var t = TailnetParsing.Tracker()
        #expect(t.status.state == .starting)
        t.apply(.init(state: 5))
        #expect(t.status.state == .starting)
        t.apply(.init(state: 2))
        #expect(t.status.state == .needsLogin && t.status.loginURL == nil)
        t.apply(.init(browseURL: "https://login.example/x"))
        #expect(t.status.loginURL == "https://login.example/x")
        // Running without addresses yet stays "starting".
        t.apply(.init(state: 6))
        #expect(t.status.state == .starting && t.status.loginURL == nil)
        t.dnsName = "joinercode-mac.tail1.ts.net"; t.addresses = ["100.64.0.5", "fd7a:115c:a1e0::5"]
        #expect(t.status == RemoteNetworkStatus(state: .running, dnsName: "joinercode-mac.tail1.ts.net", addresses: ["100.64.0.5", "fd7a:115c:a1e0::5"]))
        t.apply(.init(state: 3))
        #expect(t.status.state == .failed)
    }

    @Test func statusJSON() {
        let json = #"{"Self":{"DNSName":"joinercode-mac.tail1.ts.net.","TailscaleIPs":["100.64.0.5","fd7a:115c:a1e0::5"]}}"#
        let (name, ips) = TailnetParsing.selfInfo(Data(json.utf8))
        #expect(name == "joinercode-mac.tail1.ts.net")
        #expect(ips == ["100.64.0.5", "fd7a:115c:a1e0::5"])
        #expect(TailnetParsing.selfInfo(Data("{}".utf8)).addresses.isEmpty)
    }

    @Test func onlyTheMacsOwnTailscaleUserGetsIn() {
        let status = Data(#"{"Self":{"DNSName":"m.ts.net.","TailscaleIPs":["100.64.0.5"],"UserID":42}}"#.utf8)
        #expect(TailnetParsing.selfUserID(status) == 42)
        let mine = Data(#"{"Node":{"User":42},"UserProfile":{"ID":42,"LoginName":"me@example.com"}}"#.utf8)
        let shared = Data(#"{"Node":{"User":7},"UserProfile":{"ID":7,"LoginName":"friend@example.com"}}"#.utf8)
        let tagged = Data(#"{"Node":{"User":123456}}"#.utf8)
        #expect(TailnetParsing.admits(peer: TailnetParsing.whoisUserID(mine), owner: 42))
        #expect(!TailnetParsing.admits(peer: TailnetParsing.whoisUserID(shared), owner: 42))
        #expect(!TailnetParsing.admits(peer: TailnetParsing.whoisUserID(tagged), owner: 42))
        // Not knowing either side refuses.
        #expect(!TailnetParsing.admits(peer: 42, owner: nil))
        #expect(!TailnetParsing.admits(peer: TailnetParsing.whoisUserID(Data("not json".utf8)), owner: 42))
    }

    @Test func offerHosts() {
        let running = RemoteNetworkStatus(state: .running, dnsName: "m.ts.net", addresses: ["100.64.0.5", "fd7a:115c:a1e0::5"])
        #expect(TailnetParsing.offerHosts(running) == ["m.ts.net", "100.64.0.5"])
        #expect(TailnetParsing.offerHosts(RemoteNetworkStatus(state: .needsLogin)).isEmpty)
        #expect(EmbeddedTailnet.stripPort("100.64.0.9:51234") == "100.64.0.9")
        #expect(EmbeddedTailnet.stripPort("[fd7a::1]:5") == "fd7a::1")
    }
}

@Suite(.serialized) @MainActor
struct TailnetGatewayTests {
    @Test func offerUsesTailnetHostsWhenRunning() async throws {
        let fake = FakeTailnet(RemoteNetworkStatus(state: .running, dnsName: "joinercode-mac.tail1.ts.net", addresses: ["100.64.0.5"]))
        let rig = try await Rig { $0.tailnetFactory = { _, _ in fake } }
        defer { Task { await rig.shutdown() } }
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        #expect(offer.hosts == ["joinercode-mac.tail1.ts.net", "100.64.0.5"])
        #expect(offer.reachableRemotely)
    }

    @Test func offerFailsUntilSignedIn() async throws {
        let fake = FakeTailnet(RemoteNetworkStatus(state: .needsLogin, loginURL: "https://login.example/x"))
        let rig = try await Rig { $0.tailnetFactory = { _, _ in fake } }
        defer { Task { await rig.shutdown() } }
        do {
            _ = try await rig.mac.request(.createPairingOffer)
            Issue.record("offer was made while signed out")
        } catch let e as ClientStore.RequestError {
            #expect(e.message.contains("Sign in to Tailscale first"))
        }
        let status = try await rig.mac.request(.remoteNetworkStatus, as: RemoteNetworkStatus.self)
        #expect(status.state == .needsLogin && status.loginURL == "https://login.example/x")
        // Signing in publishes the change to the Mac app.
        fake.change(RemoteNetworkStatus(state: .running, dnsName: "m.ts.net", addresses: ["100.64.0.5"]))
        #expect(await waitFor { rig.mac.remoteNetwork?.state == .running })
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        #expect(offer.reachableRemotely)
    }

    @Test func waitsForStartingNodeToSettle() async throws {
        let fake = FakeTailnet(RemoteNetworkStatus(state: .starting))
        let rig = try await Rig { $0.tailnetFactory = { _, _ in fake } }
        defer { Task { await rig.shutdown() } }
        let task = Task { try await rig.mac.request(.createPairingOffer, as: PairingOffer.self) }
        try await Task.sleep(for: .milliseconds(200))
        fake.change(RemoteNetworkStatus(state: .running, dnsName: nil, addresses: ["100.64.0.7"]))
        let offer = try await task.value
        #expect(offer.hosts == ["100.64.0.7"])
    }

    @Test func loopbackClosesWhileTheTailnetRuns() async throws {
        let fake = FakeTailnet(RemoteNetworkStatus(state: .starting))
        let rig = try await Rig { $0.tailnetFactory = { _, _ in fake } }
        defer { Task { await rig.shutdown() } }
        _ = try? await rig.mac.request(.remoteNetworkStatus, as: RemoteNetworkStatus.self)
        fake.change(RemoteNetworkStatus(state: .running, dnsName: "m.ts.net", addresses: ["100.64.0.5"]))
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        #expect(offer.reachableRemotely)
        #expect(await waitFor { await rig.gateway.listeningAddresses.isEmpty })
        // The tailnet going away brings the loopback door back.
        fake.change(RemoteNetworkStatus(state: .failed, message: "gone"))
        #expect(await waitFor { await rig.gateway.listeningAddresses == ["127.0.0.1"] })
    }

    @Test func noTailnetMeansLoopbackOnly() async throws {
        let rig = try await Rig()
        defer { Task { await rig.shutdown() } }
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        #expect(offer.hosts == ["127.0.0.1"] && !offer.reachableRemotely)
    }
}

/// Brings up a real embedded node in a temp folder and checks it reaches the sign-in step. Needs the
/// internet and creates nothing on the tailnet; run with JC_LIVE_TAILNET=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["JC_LIVE_TAILNET"] == "1"))
struct LiveTailnetTests {
    @Test func reachesNeedsLogin() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "jctn\(UInt32.random(in: 0..<1_000_000))")
        let node = EmbeddedTailnet(directory: dir, hostname: "joinercode-test")
        let seen = Box<[RemoteNetworkStatus]>([])
        node.start(port: 0, onStatus: { s in seen.withLock { $0.append(s) } }, onConnection: { $0.cancel() })
        defer { node.stop(); try? FileManager.default.removeItem(at: dir) }
        let ok = await waitFor(timeout: 40) { seen.withLock { $0.contains { $0.state == .needsLogin && $0.loginURL?.hasPrefix("https://") == true } } }
        #expect(ok, "states: \(seen.withLock { $0.map(\.state.rawValue) })")
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.appending(path: "tailscale").path)
        #expect((attrs[.posixPermissions] as? Int) == 0o700)
    }
}
