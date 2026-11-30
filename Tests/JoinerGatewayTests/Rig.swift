import Testing
import Foundation
import CryptoKit
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit
import JoinerDaemonKit
@testable import JoinerGateway

struct ShellLauncher: SessionLauncher {
    let script: String
    func launchSpec(session: Session, project: Project, account: Account?, initialPrompt: String?) throws -> LaunchSpec {
        LaunchSpec(executable: "/bin/sh", arguments: ["-c", script], cwd: project.rootPath)
    }
}

actor Collector<T: Sendable> {
    private(set) var items: [T] = []
    func add(_ t: T) { items.append(t) }
}

@MainActor
func waitFor(_ what: String = "condition", timeout: TimeInterval = 8, _ cond: @MainActor () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await cond() { return true }
        try? await Task.sleep(for: .milliseconds(25))
    }
    return false
}

/// A temp daemon, a gateway on loopback, and a Mac-app style client (a ClientStore on the unix socket).
@MainActor
final class Rig {
    let dir: URL
    let socket: URL
    let daemon: Daemon
    var gateway: Gateway
    let config: GatewayConfiguration
    let mac: ClientStore
    let macTransport: UnixSocketTransport
    let gatewayDir: URL
    var project: Project
    var transports: [RemoteTransport] = []
    let sent = Box<[URLRequest]>([])

    init(script: String = "sleep 60", configure: (inout GatewayConfiguration) -> Void = { _ in }) async throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "jcg\(UInt32.random(in: 0..<10_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        socket = dir.appending(path: "s.sock")
        gatewayDir = dir.appending(path: "remote")
        var cfg = GatewayConfiguration()
        cfg.port = 0
        cfg.daemonSocket = socket
        cfg.directory = gatewayDir
        cfg.keyStore = InMemoryDeviceKeyStore()
        cfg.macName = "Test Mac"
        cfg.tailnetFactory = nil
        configure(&cfg)
        let box = sent
        if cfg.apnsSend == nil {
            cfg.apnsSend = { req in box.withLock { $0.append(req) }; return (200, Data()) }
        }
        config = cfg
        gateway = Gateway(configuration: cfg)
        daemon = Daemon(launcher: ShellLauncher(script: script), remote: gateway,
                        configuration: .init(socketURL: socket, stateURL: dir.appending(path: "state.json"),
                                             loginPATH: "/usr/bin:/bin", stopGrace: 1, cttyHelperPath: nil))
        try daemon.start()
        let d = daemon
        await gateway.bind { d.publishRemote($0) }
        await gateway.start()
        macTransport = UnixSocketTransport(socketURL: socket, client: .mac, clientVersion: "test")
        mac = ClientStore(transport: macTransport)
        mac.start(client: .mac, version: "test")
        project = Project(name: "Proj", kind: .other, rootPath: "/tmp")
        _ = await waitFor { self.mac.connected }
        _ = try await mac.request(.upsertProject(project))
    }

    /// Stops the gateway and starts a new one on the same files (a joinerd restart).
    func restartGateway() async throws {
        await gateway.stop()
        var cfg = config
        cfg.port = await gateway.listeningPort
        let g = Gateway(configuration: cfg)
        let d = daemon
        await g.bind { d.publishRemote($0) }
        await g.start()
        gateway = g
    }

    func shutdown() async {
        for t in transports { t.stop() }
        await gateway.stop()
        macTransport.stop()
        daemon.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    func newSession() async throws -> String {
        let json = try #require(try await mac.request(.newSession(NewSessionRequest(projectID: project.id, harnessID: "generic"))))
        struct R: Decodable { var sessionID: String }
        return try JSONDecoder().decode(R.self, from: Data(json.utf8)).sessionID
    }

    /// Runs the whole pairing flow the way the Mac app and a phone would.
    func pair(name: String = "Test iPhone", keys: DeviceKeyStore = InMemoryDeviceKeyStore()) async throws -> PairedMac {
        let offer = try await mac.request(.createPairingOffer, as: PairingOffer.self)
        let payload = try #require(PairingPayload(qrString: offer.qrPayload))
        let session = try await PairingSession.start(payload, deviceName: name, model: "iPhone17,1", keys: keys)
        #expect(await waitFor { !self.mac.pairingRequests.isEmpty })
        let request = try #require(mac.pairingRequests.first)
        #expect(request.code == session.code)
        #expect(request.deviceName == name)
        _ = try await mac.request(.confirmPairing(requestID: request.id, accept: true))
        return try await session.result()
    }

    func connect(_ pairedMac: PairedMac, keys: DeviceKeyStore) -> (RemoteTransport, ClientStore) {
        let t = RemoteTransport(mac: pairedMac, keys: keys)
        transports.append(t)
        let store = ClientStore(transport: t)
        store.start(client: .ios, version: "test")
        return (t, store)
    }
}

extension Box where Value == [URLRequest] {}

func jsonObject(_ data: Data?) throws -> [String: Any] {
    guard let data, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw RemoteError.badFrame }
    return obj
}
