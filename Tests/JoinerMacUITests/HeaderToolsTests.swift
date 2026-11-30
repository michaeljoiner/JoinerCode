import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The header's tools: which sit in the header and which in More, that each has its own shortcut, and
/// what opening one does. Plus the footer's artifacts toggle, the title's state word and the overlay
/// scroll bar setting.
@MainActor
@Suite struct HeaderToolsTests {
    typealias F = OverviewFixtures

    @Test func panelsStayInTheHeaderTheRestGoToMore() {
        #expect(HeaderTool.shown(compact: false) == [.board, .devices, .browser, .images])
        #expect(HeaderTool.overflow(compact: false, showsStore: true, canSplit: true) == [.instructions, .history, .store, .sideBySide])
        // A web project has no store listing; one agent can't go side by side.
        #expect(HeaderTool.overflow(compact: false, showsStore: false, canSplit: false) == [.instructions, .history])
    }

    @Test func compactPutsEverythingInMore() {
        #expect(HeaderTool.shown(compact: true).isEmpty)
        #expect(HeaderTool.overflow(compact: true, showsStore: true, canSplit: true) == HeaderTool.allCases)
    }

    /// Every tool is reachable: shown, or in More, in both layouts.
    @Test func everyToolIsReachable() {
        for compact in [false, true] {
            let reach = Set(HeaderTool.shown(compact: compact) + HeaderTool.overflow(compact: compact, showsStore: true, canSplit: true))
            #expect(reach == Set(HeaderTool.allCases))
        }
    }

    /// Each tool has its own shortcut, none taken by another menu item in the app.
    @Test func shortcutsAreUnique() {
        let texts = HeaderTool.allCases.map(\.shortcutText)
        #expect(Set(texts).count == texts.count)
        let taken = ["⌘N", "⌘O", "⌘1", "⌘K", "⌘;", "⇧⌘R", "⇧⌘A", "⌃⌘S", "⌘F", "⌘S", "⌘+", "⌘-", "⌘0", "⌘,"]
        for t in texts { #expect(!taken.contains(t), "\(t) is already used") }
        #expect(HeaderTool.devices.shortcutText == "⇧⌘D")
        #expect(HeaderTool.board.shortcutText == "⌥⌘B")
        #expect(HeaderTool.images.shortcutText == "⇧⌘M")
    }

    @Test func storeOnlyForAppProjects() {
        #expect(HeaderTool.showsStore(.ios))
        #expect(HeaderTool.showsStore(.iosAndAndroid))
        #expect(!HeaderTool.showsStore(.web))
    }

    @Test func togglingOpensAndClosesPagesAndPanels() {
        let model = AppModel(offline: ())
        model.store.apply(.snapshot(FullState(projects: [F.bible, F.jobs], accounts: F.accounts, sessions: F.sessions,
                                              attention: [], system: AppAtRestPerfTests.system(0.2), tasks: [], proposals: [])))
        model.rebuildRows()
        let p = F.bible.id
        model.toggle(.instructions, in: p)
        #expect(model.pages[p] == .instructions && model.isOn(.instructions, in: p))
        // A panel from a page goes back to the agents with the panel open.
        model.toggle(.board, in: p)
        #expect(model.pages[p] == nil && model.panels[p] == .board && model.isOn(.board, in: p))
        #expect(!model.isOn(.instructions, in: p))
        model.toggle(.board, in: p)
        #expect(model.panels[p] == nil)
        model.toggle(.history, in: p)
        model.toggle(.history, in: p)
        #expect(model.pages[p] == nil)
        // Side by side: bible has several live agents; jobboard's store item is greyed out.
        #expect(model.isAvailable(.sideBySide, in: p))
        model.toggle(.sideBySide, in: p)
        #expect(model.isSideBySide(in: p) && model.isOn(.sideBySide, in: p))
        model.toggle(.sideBySide, in: p)
        #expect(!model.isSideBySide(in: p))
        #expect(!model.isAvailable(.store, in: F.jobs.id))
        #expect(model.isAvailable(.store, in: p))
    }

    @Test func headerStateWord() {
        #expect(HeaderStateLabel.text(F.session("x", F.bible, "x", .done)) == "Done")
        #expect(HeaderStateLabel.text(F.session("x", F.bible, "x", .needsInput)) == "Needs you")
    }

    @Test func overlayScrollersLeaveALaunchArgumentAlone() {
        #expect(OverlayScrollers.domain(adding: [:])[OverlayScrollers.key] as? String == "WhenScrolling")
        #expect(OverlayScrollers.domain(adding: [OverlayScrollers.key: "Always"])[OverlayScrollers.key] as? String == "Always")
        // Installed, AppKit picks overlay scroll bars whatever the pointing device.
        OverlayScrollers.install()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: nil)
        #expect(UserDefaults.standard.string(forKey: OverlayScrollers.key) == "WhenScrolling")
    }
}
