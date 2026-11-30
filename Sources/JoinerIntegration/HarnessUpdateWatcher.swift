import Foundation
import JoinerProtocol
import JoinerHarness

/// Notices a harness update the moment it lands on disk. Self-updating CLIs swap a symlink
/// (`~/.local/bin/claude` -> `.../versions/2.1.x`) or rewrite their package folder, so this watches
/// the folder holding each executable and the folder its link resolves to. A change re-reads that
/// harness's version after a short settle delay and, when it moved, publishes fresh infos so the
/// daemon can mark sessions running the old version. Kernel events only; nothing runs while idle.
public final class HarnessUpdateWatcher: @unchecked Sendable {
    private let registry: HarnessRegistry
    private let publish: @Sendable ([HarnessInfo]) -> Void
    private let queue = DispatchQueue(label: "joinerd.harness-watch")
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: [HarnessID: DispatchWorkItem] = [:]

    public init(registry: HarnessRegistry, publish: @escaping @Sendable ([HarnessInfo]) -> Void) {
        self.registry = registry
        self.publish = publish
    }

    public func start() { queue.async { self.rearm() } }

    public func stop() { queue.async { self.sources.forEach { $0.cancel() }; self.sources.removeAll() } }

    /// Watches the folders for every installed harness. Called again after each update, since the
    /// link may now resolve into a different versions folder.
    private func rearm() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        var watched: [String: Set<HarnessID>] = [:]
        for (id, exe) in registry.installedHarnessExecutables() {
            let link = URL(fileURLWithPath: exe)
            for dir in [link.deletingLastPathComponent().path, link.resolvingSymlinksInPath().deletingLastPathComponent().path] {
                watched[dir, default: []].insert(id)
            }
        }
        for (dir, ids) in watched {
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                                eventMask: [.write, .rename, .delete, .link], queue: queue)
            src.setEventHandler { [weak self] in ids.forEach { self?.changed($0) } }
            src.setCancelHandler { close(fd) }
            src.resume()
            sources.append(src)
        }
    }

    /// Installers write in several steps; wait for the folder to settle before running `--version`.
    private func changed(_ id: HarnessID) {
        pending[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.recheck(id) }
        pending[id] = work
        queue.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func recheck(_ id: HarnessID) {
        pending[id] = nil
        let before = registry.infos().first { $0.id == id }?.installedVersion
        Task { [self] in
            let after = await registry.detectVersion(id)
            guard let after, after != before else { return }
            publish(registry.infos())
            queue.async { self.rearm() }
        }
    }
}
