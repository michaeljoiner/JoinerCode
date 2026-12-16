import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The agent "..." menu (5.3.5): which items each kind of session gets. Items that don't apply are
/// hidden, so the lists are exact.
@Suite struct AgentActionsMenuTests {
    typealias I = AgentMenuItem

    @Test func chatSession() {
        let f = I.Facts(chat: true, harnessHasDriver: true, canOpenInTerminal: true, driverCompacts: true, chatFirst: true,
                        checkpoints: true, permissionModes: true, models: true, subagents: 2)
        #expect(I.groups(f) == [
            [.stop, .restart, .compact, .handOff, .fork],
            [.steps, .find, .subagents(2), .openInTerminal, .panels],
            [.modelAndEffort, .permissions, .checkpoints, .usage, .rename, .nameAutomatically],
            [.remove],
        ])
    }

    /// A chat driver that can't compact, or can't hand off, loses just those items.
    @Test func chatSessionWithALesserDriver() {
        let items = I.items(I.Facts(chat: true, harnessHasDriver: true, chatFirst: true))
        #expect(!items.contains(.compact))
        #expect(!items.contains(.openInTerminal))
        #expect(!items.contains(.backToChat))
        #expect(items.contains(.steps) && items.contains(.find))
        // An older daemon (no chatFirst) shows Compact as it always did.
        #expect(I.items(I.Facts(chat: true)).contains(.compact))
    }

    @Test func terminalSessionWithADriver() {
        let f = I.Facts(chat: false, harnessHasDriver: true, chatFirst: true, models: true, updateWaiting: true)
        #expect(I.groups(f) == [
            [.stop, .restart, .compact, .handOff, .fork],
            [.backToChat, .panels],
            [.modelAndEffort, .usage, .rename, .nameAutomatically, .restartToUpdate],
            [.remove],
        ])
    }

    /// Generic has no driver: no way to chat, no Reader items.
    @Test func genericSession() {
        let items = I.items(I.Facts(chat: false, harnessHasDriver: false, chatFirst: true))
        #expect(items == [.stop, .restart, .compact, .handOff, .fork, .panels, .usage, .rename, .nameAutomatically, .remove])
    }

    @Test func endedSession() {
        let chat = I.items(I.Facts(chat: true, ended: true, harnessHasDriver: true, canOpenInTerminal: true, driverCompacts: true,
                                   chatFirst: true, permissionModes: true, updateWaiting: true))
        #expect(chat.contains(.resume))
        for gone: I in [.stop, .restart, .compact, .openInTerminal, .backToChat, .permissions, .restartToUpdate] {
            #expect(!chat.contains(gone), "\(gone)")
        }
        // An ended chat still reads back in the Reader, so Steps and Find stay.
        #expect(chat.contains(.steps) && chat.contains(.find))
        let term = I.items(I.Facts(ended: true, harnessHasDriver: true))
        #expect(term.first == .resume && !term.contains(.backToChat))
    }

    /// Coordinators stay in the terminal (A5), have a token budget and no auto naming or checkpoints.
    @Test func coordinator() {
        let items = I.items(I.Facts(coordinator: true, harnessHasDriver: true, chatFirst: true, checkpoints: true, models: true))
        #expect(!items.contains(.backToChat))
        #expect(!items.contains(.nameAutomatically))
        #expect(!items.contains(.rename))
        #expect(!items.contains(.checkpoints))
        #expect(items.contains(.dailyTokenBudget))
        #expect(items.last == .remove)
    }

    /// Back to chat asks first only while a turn runs.
    @Test func backToChatAsksWhileWorking() {
        #expect(AppModel.backToChatAsks(.working))
        #expect(AppModel.backToChatAsks(.starting))
        #expect(!AppModel.backToChatAsks(.done))
        #expect(!AppModel.backToChatAsks(.needsInput))
    }
}
