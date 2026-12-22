import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The project's tools, which left the header (5.3.3) for the agent "..." menu's Panels submenu, the
/// View menu and the palette: every one is still reachable, each has its own shortcut, and opening one
/// does what the header button did. Plus the header's state chip and the overlay scroll bar setting.
@MainActor
@Suite struct HeaderToolsTests {
    typealias F = OverviewFixtures

    /// Panels lists every tool; Store listing only for app projects, Side by side only with two agents.
    @Test func panelsListEveryTool() {
        #expect(HeaderTool.panels(showsStore: true, canSplit: true) == HeaderTool.allCases)
        #expect(HeaderTool.panels(showsStore: false, canSplit: false)
                == [.board, .devices, .browser, .images, .showcase, .instructions, .history])
    }

    /// The header holds no tools any more, and every tool is still in the agent menu (Panels) of every
    /// kind of session, so nothing became unreachable.
    @Test func noToolsInTheHeaderAllInTheMenu() {
        let kinds: [AgentMenuItem.Facts] = [
            .init(chat: true), .init(chat: false, harnessHasDriver: true), .init(), .init(ended: true), .init(coordinator: true),
        ]
        for f in kinds { #expect(AgentMenuItem.items(f).contains(.panels)) }
        #expect(Set(HeaderTool.panels(showsStore: true, canSplit: true)) == Set(HeaderTool.allCases))
    }

    @Test func titlesAreSentenceCase() {
        #expect(HeaderTool.history.title == "Past conversations")
        #expect(HeaderTool.store.title == "Store listing")
        #expect(HeaderTool.sideBySide.title == "Side by side")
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

    /// The state chip speaks only when there is something to say.
    @Test func headerStateChip() {
        func text(_ state: SessionState, failed: Bool = false) -> String? {
            HeaderStateLabel.text(F.session("x", F.bible, "x", state), failed: failed)
        }
        #expect(text(.needsInput) == "Needs you")
        #expect(text(.error) == "Failed")
        #expect(text(.exited, failed: true) == "Failed")
        #expect(text(.rateLimited) == "Rate limited")
        #expect(text(.waitingForResources) == "Waiting for memory")
        for quiet: SessionState in [.working, .starting, .done, .ready, .exited, .parked] { #expect(text(quiet) == nil) }
        #expect(HeaderStateLabel.tone(F.session("x", F.bible, "x", .needsInput)) == .attention)
        #expect(HeaderStateLabel.tone(F.session("x", F.bible, "x", .exited), failed: true) == .error)
        #expect(HeaderStateLabel.tone(F.session("x", F.bible, "x", .rateLimited)) == .muted)
    }

    /// "Terminal | Reader | Changes"; a chat is the Reader already, a coordinator has no Changes and a shell no Reader.
    @Test func viewSwitch() {
        var chat = F.session("c", F.bible, "c", .working)
        chat.chatMode = true
        let term = F.session("t", F.bible, "t", .working)
        let coord = F.session("k", F.bible, "k", .working, coordinator: true)
        #expect(SessionStrip.primaryTitle(chat) == "Reader")
        #expect(SessionStrip.primaryTitle(term) == "Terminal")
        var shell = term
        shell.harnessID = "generic"
        #expect(SessionStrip.panes(term, changes: true) == [.terminal, .reader, .changes])
        #expect(SessionStrip.panes(term, changes: false) == [.terminal, .reader])
        #expect(SessionStrip.panes(chat, changes: true) == [.terminal, .changes])
        #expect(SessionStrip.panes(coord, changes: true) == [.terminal, .reader])
        #expect(SessionStrip.panes(shell, changes: false) == [.terminal])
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
