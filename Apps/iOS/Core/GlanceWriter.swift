import Foundation
import JoinerProtocol
import JoinerCore

/// Keeps the widgets' file current. Called when the app sees a change; writes only when what a widget
/// would show changed (`sameContent`), and reloads widgets at most every 15 seconds (the system budgets
/// reloads), with one trailing reload so the last change always lands.
@MainActor
final class GlanceWriter {
    static let minReloadInterval: TimeInterval = 15

    private var last: GlanceSnapshot?
    private var lastReload = Date.distantPast
    private var trailing: Task<Void, Never>?

    /// One snapshot per computer whose state is ready, in the owner's order. Widgets show the total
    /// across computers; the computer status widget shows the first one.
    func update(_ parts: [GlanceSnapshot]) {
        guard !parts.isEmpty else { return }
        publish(Self.merge(parts))
    }

    /// `live`: whether widgets may treat this as current. False when the app is going to the
    /// background, since nothing updates the file from the store after that.
    static func part(link: any MacLink, name: String, live: Bool) -> GlanceSnapshot {
        let store = link.store
        return GlanceSnapshot.make(
            sessions: store.sessions, attention: store.attention, projects: store.projects, system: store.system,
            macName: name, live: live,
            activity: { let l = store.live($0.id); return l.activity ?? l.lastMessage })
    }

    /// Several computers in one snapshot: lists merged and trimmed, counts added up.
    static func merge(_ parts: [GlanceSnapshot]) -> GlanceSnapshot {
        guard var merged = parts.first else { return .unpaired }
        guard parts.count > 1 else { return merged }
        merged.needsYou = Array(parts.flatMap(\.needsYou).sorted { $0.since < $1.since }.prefix(GlanceSnapshot.listLimit))
        merged.needsYouCount = parts.reduce(0) { $0 + $1.needsYouCount }
        merged.running = Array(parts.flatMap(\.running).sorted { $0.since > $1.since }.prefix(GlanceSnapshot.listLimit))
        merged.runningCount = parts.reduce(0) { $0 + $1.runningCount }
        merged.savedAt = parts.map(\.savedAt).max() ?? merged.savedAt
        return merged
    }

    func publish(_ snapshot: GlanceSnapshot) {
        if let last, last.sameContent(as: snapshot) { return }
        last = snapshot
        GlanceStore.save(snapshot)
        let wait = Self.minReloadInterval - Date().timeIntervalSince(lastReload)
        if wait <= 0 {
            reload()
        } else if trailing == nil {
            trailing = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                self?.reload()
            }
        }
    }

    /// Going to the background: a reload waiting out the budget would not run while suspended.
    func flush() {
        if trailing != nil { reload() }
    }

    func clear() {
        trailing?.cancel(); trailing = nil
        last = nil
        GlanceStore.clear()
    }

    private func reload() {
        trailing?.cancel(); trailing = nil
        lastReload = .now
        GlanceStore.reloadWidgets()
    }
}
