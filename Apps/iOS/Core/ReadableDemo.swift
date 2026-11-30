import Foundation
import JoinerProtocol

/// Demo-mode answers for `readableTurns`, matching the approved "Agent: Readable" mockup.
enum ReadableDemo {
    /// The daemon reads Claude, Codex, OpenCode and Pi transcripts; the demo answers for the same set.
    static func supports(_ harnessID: HarnessID) -> Bool { ["claude", "codex", "opencode", "pi"].contains(harnessID) }

    static func turns(for sessionID: SessionID, now: Date = .now) -> [ReadableTurn] {
        func t(_ id: String, _ kind: ReadableTurn.Kind, _ text: String, ago: TimeInterval, tool: String? = nil,
               failed: Bool = false, detail: String? = nil, call: ReadableToolCall? = nil) -> ReadableTurn {
            ReadableTurn(id: "\(sessionID)-\(id)", kind: kind, text: text, detail: detail, failed: failed,
                         at: now.addingTimeInterval(-ago), tool: tool, call: call)
        }
        switch sessionID {
        case "s-release":
            return [
                t("1", .owner, "Tighten the paywall copy and keep the free week.", ago: 600),
                t("2", .agent, "I'll change the headline and button label, then update the strings file.", ago: 590),
                t("2a", .tool, "Thinking", ago: 588, tool: "Thinking",
                  call: ReadableToolCall(output: "**Checking the paywall**\nThe headline lives in Paywall.swift and the strings in Localizable.strings. I'll change both and keep the free week line as it is.")),
                t("2b", .tool, "Plan", ago: 587, tool: "TodoWrite", call: ReadableToolCall(todos: [
                    ReadableTodo(text: "Shorten the headline and button", status: .completed),
                    ReadableTodo(text: "Update the localized strings", status: .inProgress),
                    ReadableTodo(text: "Rerun the paywall tests", status: .pending),
                ])),
                t("3", .tool, "Read Views/Paywall.swift", ago: 585, tool: "Read",
                  call: ReadableToolCall(path: "/Users/demo/App/Views/Paywall.swift")),
                t("4", .tool, "Edited Views/Paywall.swift +2 -2", ago: 560, tool: "Edit", call: ReadableToolCall(
                    path: "/Users/demo/App/Views/Paywall.swift",
                    patch: [ReadablePatchHunk(oldStart: 41, newStart: 41, lines: [
                        " VStack(spacing: 12) {",
                        "-    Text(\"Start your free week, then pay monthly\")",
                        "+    Text(\"Try free for 7 days\")",
                        "         .font(.title2.weight(.semibold))",
                        "-    Button(\"Continue\") { start() }",
                        "+    Button(\"Start free week\") { start() }",
                        " }",
                    ])])),
                t("5", .tool, "Ran swift build, passed", ago: 520, tool: "Bash", call: ReadableToolCall(
                    input: "swift build --target PaywallUI", summary: "Build the paywall target",
                    output: "Building for debugging...\n[12/12] Compiling PaywallUI Paywall.swift\nBuild complete! (6.41s)")),
                t("6", .agent, "Build is green. Updating the localized strings now.\n\nThe new headline is shorter, so I'm checking it still fits on the smallest phone:\n\n```swift\nText(\"Try free for 7 days\")\n    .font(.title2.weight(.semibold))\n    .minimumScaleFactor(0.8)\n```", ago: 500),
                t("7", .tool, "Edited Resources/Localizable.strings +6 -6", ago: 470, tool: "Edit"),
                t("8", .tool, "Ran xcodebuild test, failed", ago: 300, tool: "Bash", failed: true,
                  detail: "Exit code 65\nPaywallTests.testHeadlineFits(): XCTAssertEqual failed\n(\"2\") is not equal to (\"1\")",
                  call: ReadableToolCall(input: "xcodebuild test -scheme Paywall -destination 'platform=iOS Simulator,name=iPhone 17'",
                                         summary: "Run the paywall tests",
                                         output: "Exit code 65\nPaywallTests.testHeadlineFits(): XCTAssertEqual failed\n(\"2\") is not equal to (\"1\")")),
                t("9", .agent, "One snapshot test failed because the headline now wraps to one line instead of two. That is the intended change, so I'll update the reference image and rerun.", ago: 280),
                t("10", .tool, "Searched PaywallTests", ago: 260, tool: "Grep"),
            ]
        case "s-gateway":
            return [
                t("1", .owner, "Add the allow list for the new readable command and test it.", ago: 900),
                t("2", .agent, "Adding `readableTurns` as a read-only forward, then covering both device modes in the gateway tests.", ago: 880),
                t("3", .tool, "Edited JoinerGateway/AllowList.swift +1 -1", ago: 850, tool: "Edit"),
                t("4", .tool, "Edited GatewayTests/GatewayTests.swift +2 -0", ago: 800, tool: "Edit"),
                t("5", .tool, "Ran scripts/test.sh, passed", ago: 700, tool: "Bash"),
            ]
        case "s-webhook":
            return [
                t("1", .owner, "Retry failed webhooks with backoff.", ago: 400),
                t("2", .agent, "Retries can live in the existing `jobs` table or in a new `events` table. Which one do you want?", ago: 380),
            ]
        default:
            return [
                t("1", .owner, "Export last month's invoices as CSV.", ago: 90000),
                t("2", .tool, "Edited Billing/Export.swift +42 -0", ago: 89000, tool: "Write"),
                t("3", .agent, "Done. The export writes one row per invoice and includes the tax column.", ago: 88000),
            ]
        }
    }

    static func subagentTurns(_ id: String, now: Date = .now) -> [ReadableTurn] {
        func t(_ n: String, _ kind: ReadableTurn.Kind, _ text: String, ago: TimeInterval, tool: String? = nil,
               failed: Bool = false, detail: String? = nil) -> ReadableTurn {
            ReadableTurn(id: "\(id)-\(n)", kind: kind, text: text, detail: detail, failed: failed,
                         at: now.addingTimeInterval(-ago), tool: tool)
        }
        switch id {
        case "sub-strings":
            return [
                t("1", .owner, "List every user-facing string in the paywall flow with its file and key. Don't edit anything.", ago: 540),
                t("2", .tool, "Searched paywall", ago: 535, tool: "Grep"),
                t("3", .tool, "Read Views/Paywall.swift", ago: 530, tool: "Read"),
                t("4", .tool, "Read Resources/Localizable.strings", ago: 520, tool: "Read"),
                t("5", .agent, "Found 9 strings. The headline and button live in `Localizable.strings` under `paywall.*`; the legal footer is hard-coded in `PaywallFooter.swift`.", ago: 470),
            ]
        case "sub-sizes":
            return [
                t("1", .owner, "Render the new headline at the smallest Dynamic Type sizes and report any wrapping.", ago: 400),
                t("2", .tool, "Ran xcrun simctl boot iPhone SE, failed", ago: 380, tool: "Bash", failed: true,
                  detail: "Exit code 149\nUnable to boot device: device limit reached (2 of 2)"),
            ]
        default:
            return [
                t("1", .owner, "Rerun the paywall snapshot tests and replace the reference images that changed on purpose.", ago: 95),
                t("2", .tool, "Read Tests/PaywallTests.swift", ago: 90, tool: "Read"),
                t("3", .tool, "Edited Tests/PaywallTests.swift +1 -1", ago: 70, tool: "Edit"),
                t("4", .tool, "Ran xcodebuild test", ago: 40, tool: "Bash"),
            ]
        }
    }

    static func page(for session: Session?, extra: [ReadableTurn], after: String?) -> ReadableTurnsPage {
        guard let session, supports(session.harnessID) else {
            return .unavailable("The Reader isn't available for this agent yet.")
        }
        let all = turns(for: session.id) + extra
        var start = max(0, all.count - 200)
        if let after, let i = all.firstIndex(where: { $0.id == after }) { start = i }
        return ReadableTurnsPage(available: true, turns: Array(all[start...]), cursor: all.last?.id)
    }
}
