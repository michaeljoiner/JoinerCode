import Testing
import Foundation
import JoinerProtocol
import JoinerRemoteKit
@testable import JoinerGateway

/// A manual harness for checking another client (the Android app) against the real gateway. Off unless
/// `JOINER_ANDROID_HARNESS` names a folder: then it runs a temp daemon and the gateway on loopback at
/// `JOINER_ANDROID_HARNESS_PORT` (default 47651), writes a fresh pairing code to `qr.txt` in that folder,
/// accepts every pairing request (writing its six digits to `code.txt`), and waits for the paired phone to
/// connect, writing `paired` and then `connected` to `status.txt`. Touch `stop` in the folder to end early. Everything lives in a temp folder; it never
/// touches the real daemon. Reach it from a phone with `adb reverse tcp:47651 tcp:47651`.
@Suite struct AndroidHarnessTests {
    @MainActor @Test func pairsAndConnectsAnExternalClient() async throws {
        guard let folder = ProcessInfo.processInfo.environment["JOINER_ANDROID_HARNESS"] else { return }
        let out = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let port = UInt16(ProcessInfo.processInfo.environment["JOINER_ANDROID_HARNESS_PORT"] ?? "") ?? 47651
        let wait = Double(ProcessInfo.processInfo.environment["JOINER_ANDROID_HARNESS_WAIT"] ?? "") ?? 240
        let log = Box<[String]>([])
        let rig = try await Rig {
            $0.port = port
            $0.offerLifetime = wait
            $0.pairingConfirmTimeout = wait
            $0.log = { line in log.withLock { $0.append(line) } }
        }
        defer { Task { await rig.shutdown() } }
        func status(_ s: String) { try? Data((s + "\n").utf8).write(to: out.appending(path: "status.txt")) }
        func flushLog() { try? Data(log.withLock { $0 }.joined(separator: "\n").utf8).write(to: out.appending(path: "gateway.log")) }
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        try Data(offer.qrPayload.utf8).write(to: out.appending(path: "qr.txt"))
        status("waiting")
        let paired = await waitFor(timeout: wait) {
            if let r = rig.mac.pairingRequests.first {
                try? Data(r.code.utf8).write(to: out.appending(path: "code.txt"))
                _ = try? await rig.mac.request(.confirmPairing(requestID: r.id, accept: true))
            }
            flushLog()
            return rig.mac.devices.count == 1
        }
        status(paired ? "paired" : "not paired")
        #expect(paired)
        guard paired else { flushLog(); return }
        let online = await waitFor(timeout: wait) { flushLog(); return rig.mac.devices.first?.online == true }
        status(online ? "connected" : "paired, never connected")
        #expect(online)
        // Keep the gateway up while the phone is driven (`JOINER_ANDROID_HARNESS_HOLD` seconds, default 8),
        // writing the sessions the phone starts to `sessions.txt`.
        let hold = Double(ProcessInfo.processInfo.environment["JOINER_ANDROID_HARNESS_HOLD"] ?? "") ?? 8
        let end = Date().addingTimeInterval(hold)
        while Date() < end {
            let lines = rig.mac.sessions.map { "\($0.id) \($0.harnessID) role=\($0.role?.rawValue ?? "worker") worktree=\($0.worktree != nil) title=\($0.title)" }
            try? Data(lines.joined(separator: "\n").utf8).write(to: out.appending(path: "sessions.txt"))
            if FileManager.default.fileExists(atPath: out.appending(path: "stop").path) { break }
            try await Task.sleep(for: .seconds(1))
        }
        flushLog()
    }

    /// A pairing attempt with an older code (one made before a daemon restart, say) used to fail without a word in the log.
    @MainActor @Test func refusedHandshakesAreLoggedWithAReason() async throws {
        let log = Box<[String]>([])
        let rig = try await Rig { $0.log = { line in log.withLock { $0.append(line) } } }
        defer { Task { await rig.shutdown() } }
        let offer = try await rig.mac.request(.createPairingOffer, as: PairingOffer.self)
        let good = try #require(PairingPayload(qrString: offer.qrPayload))
        // An older code: the right Mac key and port, a different secret.
        let old = PairingPayload(macName: good.macName, macPublicKey: good.macPublicKey, hosts: good.hosts, port: good.port,
                                 secret: Data(repeating: 3, count: 32), expiresAt: good.expiresAt)
        await #expect(throws: (any Error).self) {
            _ = try await PairingSession.start(old, deviceName: "Old code", model: nil, keys: InMemoryDeviceKeyStore())
        }
        #expect(await waitFor { log.withLock { $0 }.contains { $0.contains("no proof of the pairing code") } })
        // The secret never reaches the log.
        #expect(!log.withLock { $0 }.contains { $0.contains(good.secret.base64EncodedString()) })
    }
}
