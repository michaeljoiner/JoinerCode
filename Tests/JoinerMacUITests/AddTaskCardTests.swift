import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// "Add task" in the board's To do column.
@MainActor
@Suite(.serialized) struct AddTaskCardTests {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots

    final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }
    @Observable final class Added { var titles: [String] = [] }

    /// Return adds and leaves the field ready for the next task; Esc closes it.
    @Test func returnAddsAndKeepsTheFieldOpen() async throws {
        let added = Added()
        let window = KeyWindow(contentRect: NSRect(x: -9000, y: -9000, width: 320, height: 200), styleMask: [.borderless],
                               backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: AddTaskCard(editing: true) { added.titles.append($0) }.frame(width: 300))
        window.makeKeyAndOrderFront(nil)
        defer { window.contentView = nil; window.orderOut(nil) }
        await UIPump.pump(0.5)

        for title in ["Fix the share sheet", "Ship 1.9.1"] {
            let editor = try #require(window.firstResponder as? NSTextView, "the field isn't focused before \(title)")
            editor.insertText(title, replacementRange: editor.selectedRange())
            await UIPump.pump(0.2)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            await UIPump.pump(0.4)
        }
        #expect(added.titles == ["Fix the share sheet", "Ship 1.9.1"])

        let editor = try #require(window.firstResponder as? NSTextView)
        // Blank: nothing to add.
        editor.insertText("  ", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await UIPump.pump(0.3)
        #expect(added.titles.count == 2)
        (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await UIPump.pump(0.4)
        #expect(!(window.firstResponder is NSTextView))
    }

    static func tasks() -> [BoardTask] {
        let todo = ["App Store Connect: inventory, then create offers", "Duo verification for fixes #45 and #47",
                    "Proposal: open iPhone Duo onboarding uses both pages"]
        var out = todo.enumerated().map { BoardTask(projectID: F.bible.id, number: 13 + $0, title: $1) }
        var doing = BoardTask(projectID: F.bible.id, number: 156, title: "Spanish narrator bake-off")
        doing.status = .inProgress
        out.append(doing)
        return out
    }

    /// Writes `win-board-*.png` only when JOINER_SNAPSHOT_DIR is set.
    @Test func boardSnapshots() async throws {
        guard W.dir != nil else { return }
        for (w, h) in [(1180.0, 700.0), (1700, 900)] {
            try await W.shoot(await W.host(.project(F.bible.id), width: w, height: h) { m in
                for t in Self.tasks() { m.store.apply(.taskUpserted(t)) }
                m.panels[F.bible.id] = .board
            }, "board-\(Int(w))")
        }
        let window = KeyWindow(contentRect: NSRect(x: -9000, y: -9000, width: 340, height: 130), styleMask: [.borderless],
                               backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: AddTaskCard(editing: true) { _ in }.padding(20).frame(width: 340, height: 130)
            .background(Color(white: 0.08)).environment(\.colorScheme, .dark))
        window.makeKeyAndOrderFront(nil)
        await UIPump.pump(0.6)
        try await W.shoot(AppAtRestPerfTests.Hosted(model: AppModel(offline: ()), window: window), "board-add-open")
    }
}
