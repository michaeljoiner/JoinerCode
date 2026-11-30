import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The header and toolbar over an agent's terminal at a narrow, a medium and a wide window, the
/// coordinator's header, and the header at 160% zoom with a long agent name. Writes `win-polish-*.png`
/// only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct HeaderPolishSnapshots {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots

    /// A long name, the kind that used to collapse to "..." when zoomed in.
    static func longName(_ m: AppModel) {
        guard var s = m.store.session("b-reader") else { return }
        s.title = "Fix the verse share sheet on small phones"
        m.store.apply(.sessionUpserted(s))
        m.rebuildRows()
    }

    @Test func toolbarAndHeader() async throws {
        guard W.dir != nil else { return }
        for (w, h) in [(1180.0, 800.0), (1440, 900), (1800, 1000)] {
            try await W.shoot(await W.host(.project(F.bible.id), width: w, height: h, agent: "b-reader"), "polish-header-\(Int(w))")
        }
        // The coordinator, done: the "Mow › Coordinator ● Done" header.
        try await W.shoot(await W.host(.project(F.bible.id), width: 1180, height: 800, agent: "b-coord"), "polish-coord-1180")
        // Zoomed to 160%, with a long agent name.
        UIScale.shared.preview(1.6)
        defer { UIScale.shared.preview(1) }
        for (w, h) in [(1180.0, 800.0), (1800, 1000)] {
            try await W.shoot(await W.host(.project(F.bible.id), width: w, height: h, agent: "b-reader", setup: Self.longName),
                              "polish-zoom160-\(Int(w))")
        }
    }
}
