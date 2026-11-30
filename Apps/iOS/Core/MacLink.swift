import Foundation
import os
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// One paired computer (the protocol kept its first name). The app renders from `store` and sends commands through it.
/// The real implementation (RemoteKitLink) wraps JoinerRemoteKit; `DemoLink` is used for `-demo` and previews.
@MainActor
protocol MacLink: AnyObject {
    var store: ClientStore { get }
    /// Last measured round trip to the Mac, milliseconds. Nil while unknown.
    var roundTripMS: Int? { get }
    /// True while the secure channel to the Mac is up. Implementations must be `@Observable`.
    var isReachable: Bool { get }
    /// Display name of the paired Mac ("Mac mini").
    var macName: String { get }
    /// Address the app connects to ("mac-mini.tail1234.ts.net").
    var address: String { get }
    func connect()
    func disconnect()
    /// Raw PTY bytes for one session: current screen first, then live. Ends when the task is cancelled.
    func terminal(_ sessionID: SessionID) -> AsyncStream<Data>
    func registerPush(token: Data) async throws
    /// True once the store holds a snapshot that came from the Mac in this run (not the saved copy).
    var hasLiveSnapshot: Bool { get }
    /// The Mac made this phone watch only: it reads but doesn't act (no terminal keys). Observable.
    var isReadOnly: Bool { get }
    /// Unpairing: asks the Mac to forget this phone. Best effort, returns quickly.
    func revokeSelf() async
    /// Unpairing: stops reconnecting for good.
    func shutdown()
}

extension MacLink {
    var hasLiveSnapshot: Bool { isReachable }
    var isReadOnly: Bool { false }
    func revokeSelf() async {}
    func shutdown() {}
}

/// A phone that scanned the QR and waits for the owner to confirm on the Mac.
protocol PendingPairing: Sendable {
    /// Six digits, the same as the Mac shows.
    var code: String { get }
    /// Returns the paired computer's id once the owner confirms on the computer; throws when rejected
    /// or expired. The record is saved by then (a computer already paired is updated, not added).
    func result() async throws -> String
}

protocol PairingFlow: Sendable {
    func start(qr: String, deviceName: String) async throws -> PendingPairing
}

/// App-level glue between pairing, persistence of the paired computers and their links.
/// The live backend keeps them in the App Group; demo mode and previews use `DemoBackend`.
@MainActor
protocol AppBackend: AnyObject {
    var pairing: PairingFlow { get }
    /// Every paired computer, in the owner's order. Migrates the old single record on first launch.
    func loadComputers() -> PairedComputerList
    func saveComputers(_ list: PairedComputerList)
    /// A new link for one computer. Not connected yet.
    func makeLink(for computer: PairedComputer) -> MacLink
    /// Deletes what belongs to that computer alone: its device key. The list is saved separately.
    func forgetKey(of computer: PairedComputer)
    /// The list was migrated from the old single record on this launch.
    var migratedFromSingleRecord: Bool { get }
}

/// Failures the app recovers from on its own (token sends, cache writes, unpairing), for Console.
enum AppLog {
    static let push = Logger(subsystem: "com.joinercode.ios", category: "push")
    static let cache = Logger(subsystem: "com.joinercode.ios", category: "cache")
    static let link = Logger(subsystem: "com.joinercode.ios", category: "link")
}

struct AppError: LocalizedError, Sendable {
    var message: String
    var errorDescription: String? { message }
}
