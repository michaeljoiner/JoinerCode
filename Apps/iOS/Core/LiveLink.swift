import Foundation
import Observation
import Security
import os
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// Where the paired computers live: the App Group container, so the notification service extension
/// can read the push keys and open encrypted payloads. Each device's private key stays in the
/// Keychain (this device only); the file holds public keys, addresses and push keys, with
/// complete-until-first-unlock file protection. `PairedComputerStore` reads and writes it.
enum PairedMacStore {
    static let appGroup = GlanceStore.appGroup

    static var directory: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}

/// The phone's model identifier ("iPhone17,1"), shown on the Mac next to the device name.
private func deviceModel() -> String? {
    var info = utsname()
    uname(&info)
    let id = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    return id.isEmpty ? nil : id
}

/// One paired computer over JoinerRemoteKit: the secure channel to the gateway on the Mac's Tailscale
/// address, with reconnect and missed-event replay handled by `RemoteTransport`.
@MainActor
@Observable
final class RemoteKitLink: MacLink {
    let store: ClientStore
    private(set) var isReachable = false
    private(set) var hasLiveSnapshot = false
    /// From the Mac's welcome, including the second one the gateway sends when the Mac flips the switch.
    private(set) var isReadOnly = false
    let macName: String
    let address: String
    @ObservationIgnored fileprivate let transport: RemoteTransport
    @ObservationIgnored private let deviceID: DeviceID
    @ObservationIgnored private var stateTask: Task<Void, Never>?
    @ObservationIgnored private var readOnlyTask: Task<Void, Never>?
    @ObservationIgnored private var featuresTask: Task<Void, Never>?
    @ObservationIgnored private var started = false

    init(mac: PairedMac, keys: DeviceKeyStore) {
        let transport = RemoteTransport(mac: mac, keys: keys, appVersion: Bundle.main.shortVersion, dialer: TailnetDialer())
        self.transport = transport
        deviceID = mac.deviceID
        macName = mac.name
        address = mac.hosts.first ?? ""
        let flag = LiveSnapshotFlag()
        store = ClientStore(transport: SnapshotWatchingTransport(base: transport, flag: flag), liveFieldsPerSession: true)
        flag.link = self
    }

    func connect() {
        Tailnet.shared.recoverIfFailed()
        Tailnet.shared.resumed()   // before the redial, which waits for it
        transport.setForeground(true)
        guard !started else { return }
        started = true
        transport.start()
        store.start(client: .ios, version: Bundle.main.shortVersion)
        // "Disconnected" waits out a short grace period, so a blip that heals in a few seconds
        // (a Wi-Fi to cellular handover, a relay switch) never flickers the status in the UI.
        stateTask = Task { [weak self, transport] in
            for await up in gracedConnectionStates(transport.connectionStates(), grace: .seconds(6)) {
                guard let self else { return }
                self.isReachable = up
            }
        }
        readOnlyTask = Task { [weak self, transport] in
            for await on in transport.readOnlyStates() {
                guard let self else { return }
                if self.isReadOnly != on { self.isReadOnly = on }
            }
        }
        // The gateway relays the daemon's features in its own welcome; older gateways never send them,
        // and the store keeps its evidence fallback.
        featuresTask = Task { [weak self, transport] in
            for await list in transport.featureLists() {
                guard let self else { return }
                self.store.setDaemonFeatures(list)
            }
        }
    }

    /// The keepalive's last round trip, read when a screen draws the connection line. Not observed:
    /// the line picks up a newer value on its next redraw, with no timer to refresh it.
    var roundTripMS: Int? {
        guard isReachable, let d = transport.roundTripTime else { return nil }
        return Int(d.components.seconds) * 1000 + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Going to the background: stop keepalives; the connection drops on its own when iOS suspends us.
    func disconnect() {
        Tailnet.shared.suspended()
        transport.setForeground(false)
    }

    fileprivate func markLiveSnapshot() {
        if !hasLiveSnapshot { hasLiveSnapshot = true }
    }

    /// Only over a link that is up: dialing again would need the key unpairing just deleted.
    func revokeSelf() async {
        guard isReachable else { return }
        do {
            _ = try await store.request(.revokeDevice(id: deviceID), timeout: .seconds(3))
        } catch {
            AppLog.link.error("Revoking this device on the Mac failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func shutdown() {
        stateTask?.cancel(); stateTask = nil
        readOnlyTask?.cancel(); readOnlyTask = nil
        featuresTask?.cancel(); featuresTask = nil
        transport.stop()
    }

    func terminal(_ sessionID: SessionID) -> AsyncStream<Data> { transport.attach(sessionID: sessionID) }

    func registerPush(token: Data) async throws {
        try await transport.registerPush(token: token, environment: PushEnvironment.current)
    }
}

/// Tells the link when a snapshot from the Mac has reached the store.
@MainActor
private final class LiveSnapshotFlag {
    weak var link: RemoteKitLink?
    func mark() { link?.markLiveSnapshot() }
}

/// The store's view of the transport, unchanged except that a snapshot from the Mac is noted. The
/// note goes onto the main actor after the event, so the store has applied the snapshot first: until
/// then the store may hold only the saved copy, which must not drive Live Activities.
private struct SnapshotWatchingTransport: DaemonTransport {
    let base: RemoteTransport
    let flag: LiveSnapshotFlag

    func send(_ envelope: CommandEnvelope) async throws { try await base.send(envelope) }

    func events() -> AsyncStream<ServerEvent> {
        let upstream = base.events()
        let flag = flag
        return AsyncStream { cont in
            let task = Task {
                for await event in upstream {
                    cont.yield(event)
                    if case .snapshot = event { Task { @MainActor in flag.mark() } }
                }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    func connectionStates() -> AsyncStream<Bool> { base.connectionStates() }
    var sendsHelloOnConnect: Bool { base.sendsHelloOnConnect }
}

enum PushEnvironment {
    /// Xcode installs use the sandbox APNs host; TestFlight builds use production.
    static var current: String {
        #if DEBUG
        "development"
        #else
        "production"
        #endif
    }
}

@MainActor
final class LiveBackend: AppBackend {
    nonisolated static let keyService = "com.joinercode.device"
    private(set) var migratedFromSingleRecord = false

    struct Pending: PendingPairing {
        let session: PairingSession
        let keyAccount: String
        var code: String { session.code }
        func result() async throws -> String {
            let mac = try await withTaskCancellationHandler {
                try await session.result()
            } onCancel: {
                session.cancel()
            }
            let dir = PairedMacStore.directory
            var list = PairedComputerStore.load(in: dir).list
            let replaced = list.upsert(mac, keyAccount: keyAccount)
            try PairedComputerStore.save(list, in: dir)
            // Paired again: the old key for this computer is no longer used by anything.
            if let replaced, replaced.keyAccount != keyAccount { LiveBackend.deleteKey(account: replaced.keyAccount) }
            return mac.id
        }
    }

    struct Flow: PairingFlow {
        func start(qr: String, deviceName: String) async throws -> PendingPairing {
            let text = qr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let payload = PairingPayload(qrString: text) else {
                throw AppError(message: "That isn't a JoinerCode pairing code. On your computer open JoinerCode Settings, Devices, Add phone.")
            }
            guard payload.expiresAt > .now else {
                throw AppError(message: "That code expired. Make a new one on your computer.")
            }
            // Every pairing gets its own device key, so forgetting one computer never touches another.
            let account = PairedComputerStore.newKeyAccount()
            let keys = KeychainDeviceKeyStore(service: LiveBackend.keyService, account: account)
            do {
                let session = try await PairingSession.start(payload, deviceName: deviceName, model: deviceModel(),
                                                             keys: keys, dialer: TailnetDialer())
                return Pending(session: session, keyAccount: account)
            } catch {
                LiveBackend.deleteKey(account: account)
                throw AppError(message: "Couldn't reach that computer. Check that Tailscale is running on it and signed in to the same account. (\(error))")
            }
        }
    }

    var pairing: PairingFlow { Flow() }

    func loadComputers() -> PairedComputerList {
        let dir = PairedMacStore.directory
        let loaded = PairedComputerStore.load(in: dir)
        if loaded.migrated {
            migratedFromSingleRecord = true
            do { try PairedComputerStore.save(loaded.list, in: dir) } catch {
                AppLog.link.error("Saving the migrated computer list failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return loaded.list
    }

    func saveComputers(_ list: PairedComputerList) {
        do { try PairedComputerStore.save(list, in: PairedMacStore.directory) } catch {
            AppLog.link.error("Saving the computer list failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func makeLink(for computer: PairedComputer) -> MacLink {
        RemoteKitLink(mac: computer.mac, keys: KeychainDeviceKeyStore(service: Self.keyService, account: computer.keyAccount))
    }

    func forgetKey(of computer: PairedComputer) { Self.deleteKey(account: computer.keyAccount) }

    nonisolated static func deleteKey(account: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: keyService,
                                    kSecAttrAccount as String: account]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            AppLog.link.error("Deleting a device key failed: \(status, privacy: .public)")
        }
    }
}

extension Bundle {
    var shortVersion: String { (infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0" }
}
