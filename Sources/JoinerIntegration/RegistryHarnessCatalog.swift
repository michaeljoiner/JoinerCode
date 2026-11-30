import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness

/// `HarnessCatalog` over `HarnessRegistry` (what is installed) and `HarnessUpdater` (versions, updates).
public final class RegistryHarnessCatalog: HarnessCatalog {
    public let registry: HarnessRegistry
    public let updater: HarnessUpdater
    private let daemon: DaemonHandle

    public init(registry: HarnessRegistry, updater: HarnessUpdater? = nil, daemon: DaemonHandle) {
        self.registry = registry
        self.updater = updater ?? HarnessUpdater(registry: registry)
        self.daemon = daemon
    }

    public func infos() -> [HarnessInfo] { registry.infos() }

    public func checkUpdates() async -> [HarnessInfo] { await updater.checkAll() }

    /// The daemon has already decided this is a good time (no working agent of this harness).
    public func update(_ id: HarnessID) async throws {
        _ = try await updater.update(id: id)
    }

    public func releaseNotes(_ id: HarnessID) async throws -> HarnessReleaseNotes {
        try await updater.releaseNotes(id: id)
    }

    public func setAutoUpdate(_ id: HarnessID, enabled: Bool) -> [HarnessInfo] {
        registry.setAutoUpdate(id, enabled)
        return registry.infos()
    }

    public func setLaunchDefaults(_ id: HarnessID, _ defaults: HarnessLaunchDefaults?) -> [HarnessInfo] {
        registry.setLaunchDefaults(id, defaults)
        return registry.infos()
    }

    /// Detects installed versions right away, then checks for updates now and every `interval` (a few times a day; the app also asks when it comes to the front).
    /// Each result goes to `publish`. Cancel the returned task to stop.
    @discardableResult
    public func startPeriodicChecks(every interval: Duration = .seconds(8 * 3600),
                                    publish: @escaping @Sendable ([HarnessInfo]) -> Void) -> Task<Void, Never> {
        Task { [registry, updater] in
            publish(await registry.detectVersions())
            while !Task.isCancelled {
                publish(await updater.checkAll())
                try? await Task.sleep(for: interval)
            }
        }
    }
}
