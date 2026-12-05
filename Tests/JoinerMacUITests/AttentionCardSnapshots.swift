import AppKit
import SwiftUI
import Testing
import JoinerProtocol
@testable import JoinerMacUI

/// The card over an agent's terminal in each state. Writes `win-card-*.png` only when
/// JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct AttentionCardSnapshots {
    typealias F = OverviewFixtures
    static let question = Attention(sessionID: "snap", kind: .question, title: "Which color do you want for the header bar of the app?",
                                    options: [AttentionOption(id: "s0", label: "Red", keystrokes: "1"),
                                              AttentionOption(id: "s1", label: "Green", keystrokes: "2"),
                                              AttentionOption(id: "s2", label: "Blue", keystrokes: "3")], acceptsText: true)
    static let permission = Attention(sessionID: "snap", kind: .permission, title: "Allow Bash?", detail: "npm install --save-dev vitest",
                                      options: [AttentionOption(id: "allow", label: "Allow", keystrokes: "", role: .allow),
                                                AttentionOption(id: "always", label: "Always allow", keystrokes: "", role: .allowAlways),
                                                AttentionOption(id: "deny", label: "Deny", keystrokes: "", role: .deny)], acceptsText: true)
    static let terminal = Attention(sessionID: "snap", kind: .question, title: "Waiting on a prompt in the terminal",
                                    detail: "JoinerCode typed your answer twice and the prompt is still open. Answer it in the terminal.")

    private func shoot(_ a: Attention, _ name: String, width: CGFloat = 760, setup: (AppModel) -> Void = { _ in }) async throws {
        guard WindowSnapshots.dir != nil else { return }
        let model = AppModel(offline: ())
        var s = try #require(AppAtRestPerfTests.sessions.first)
        s.id = "snap"
        model.store.apply(.snapshot(FullState(projects: [F.bible], accounts: F.accounts, sessions: [s], attention: [a],
                                              system: AppAtRestPerfTests.system(0.2), policy: .recommended, tasks: [], proposals: [])))
        model.store.apply(.welcome(wireVersion: 1, daemonVersion: "snapshot"))   // connected: the buttons are live
        setup(model)
        let size = NSSize(width: JC.z(width), height: JC.z(300))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Color(white: 0.08)
            .overlay(alignment: .bottom) { AttentionBar(sessionID: "snap").padding(JC.z(14)) }
            .frame(width: size.width, height: size.height)
            .environment(model).preferredColorScheme(.dark))
        window.orderFrontRegardless()
        await UIPump.pump(1.0)
        try await WindowSnapshots.shoot(AppAtRestPerfTests.Hosted(model: model, window: window), "card-" + name)
    }

    @Test func question() async throws { try await shoot(Self.question, "question") }
    @Test func permission() async throws { try await shoot(Self.permission, "permission") }
    @Test func focused() async throws { try await shoot(Self.question, "focused") { $0.cardFocus = Self.question.id } }
    @Test func folded() async throws { try await shoot(Self.question, "folded") { $0.collapsedAttention = [Self.question.id] } }
    @Test func terminalOnly() async throws { try await shoot(Self.terminal, "terminal") }
    @Test func narrow() async throws { try await shoot(Self.permission, "narrow", width: 380) }
}
