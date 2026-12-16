import Testing
@testable import JoinerDaemonKit

/// OpenCode 2 screens rendered from real sessions on 2026-12-14 (beta-19271, MonopolyDeal).
@Suite struct ScreenStatusTests {
    static let idle = """
                         ┃  Ask anything… "What is the tech stack of this project?"
                         ┃
                         ┃  Build · DeepSeek V4.1 Flash 1214 OpenCode Go · high
                         ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀
                         ~/Websites/MonopolyDeal                   shift+tab agents  ctrl+p commands
        ⊙ 1 MCP /mcps                                                                               0.0.0-beta-19271

        """

    static let working = """
             % WebFetch https://developers.cloudflare.com/pages/platform/limits/
             ⠴ Thinking
          ┃
          ┃  Build · DeepSeek V4.1 Flash 1214 OpenCode Go · high
          ╹▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀▀
           ⬝⬝⬝⬝⬝⬝⬝⬝ esc interrupt                                65.5K (7%) · $0.01  ctrl+p commands    ~/Websites/MonopolyDeal
        """

    private func lines(_ s: String) -> [String] { s.components(separatedBy: "\n") }

    @Test func promptFooterIsIdle() {
        #expect(ScreenStatus.state(harness: "opencode2", lines: lines(Self.idle)) == .idle)
    }

    @Test func interruptHintIsWorkingEvenWithTheCommandsHint() {
        #expect(ScreenStatus.state(harness: "opencode2", lines: lines(Self.working)) == .working)
        let again = Self.working.replacingOccurrences(of: "esc interrupt", with: "esc again to interrupt")
        #expect(ScreenStatus.state(harness: "opencode2", lines: lines(again)) == .working)
    }

    @Test func anInterruptHintHigherUpTheScreenDoesNotCount() {
        let quoted = "esc interrupt was mentioned in the transcript\n\n" + Self.idle
        #expect(ScreenStatus.state(harness: "opencode2", lines: lines(quoted)) == .idle)
    }

    @Test func unknownScreensAndOtherHarnessesSayNothing() {
        #expect(ScreenStatus.state(harness: "opencode2", lines: ["Loading…", ""]) == nil)
        #expect(ScreenStatus.state(harness: "claude", lines: lines(Self.idle)) == nil)
    }
}
