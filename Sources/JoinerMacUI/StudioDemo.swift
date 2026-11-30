import Foundation
import JoinerProtocol

/// Demo-mode replies for the Devices, Store and Instructions screens.
enum StudioDemo {
    static func stack(projectID: ProjectID, harnessID: HarnessID, accountID: AccountID?, state: FullState) -> InstructionStack {
        let root = state.projects.first { $0.id == projectID }?.rootPath ?? "~"
        let home = NSHomeDirectory()
        let user = InstructionSource(path: home + "/.claude/CLAUDE.md", scope: .user, load: .launch, tokens: 1200, lines: 48,
                                     note: "all accounts", confirmed: true)
        let agents = InstructionSource(path: root + "/AGENTS.md", scope: .project, load: .launch, tokens: 2800, lines: 84,
                                       note: "source of truth", confirmed: true)
        let rules = InstructionSource(path: root + "/.claude/rules/swift.md", scope: .rules, load: .glob, tokens: 600, lines: 22, glob: "**/*.swift")
        let android = InstructionSource(path: root + "/android/CLAUDE.md", scope: .nested, load: .lazy, tokens: 1100, lines: 40)
        switch harnessID {
        case "claude":
            return InstructionStack(projectID: projectID, harnessID: harnessID, accountID: accountID, sources: [
                user, agents,
                InstructionSource(path: root + "/CLAUDE.md", scope: .project, load: .launch, tokens: 300, lines: 7, note: "@AGENTS.md + 6 lines"),
                InstructionSource(path: home + "/.claude/projects/fitness/memory/MEMORY.md", scope: .memory, load: .launch, tokens: 900, lines: 60,
                                  note: "first 200 lines"),
                InstructionSource(path: home + "/.claude/skills", scope: .skills, load: .launch, tokens: 900, lines: 4, note: "4 skills, names only"),
                rules, android,
            ], launchTokens: 6100)
        case "opencode":
            var dup = user
            dup.note = "also read by Claude: counted twice"
            return InstructionStack(projectID: projectID, harnessID: harnessID, accountID: accountID, sources: [
                agents, dup, rules.with(load: .ignored, note: "Claude rules are not read"),
            ], launchTokens: 4000)
        default:
            return InstructionStack(projectID: projectID, harnessID: harnessID, accountID: accountID,
                                    sources: [agents, user.with(load: .ignored, note: "not read by this harness")], launchTokens: 2800)
        }
    }

    static func lint(state: FullState, projectID: ProjectID) -> [LintFinding] {
        let root = state.projects.first { $0.id == projectID }?.rootPath ?? "~"
        return [
            LintFinding(ruleID: "dead-path", severity: .warning, path: root + "/AGENTS.md", line: 9,
                        message: "Line 9 points at src/legacy/Timer.swift, which was deleted in PR #48.", fixID: "remove-line-9", fixTitle: "Remove line"),
            LintFinding(ruleID: "double-load", severity: .warning, path: NSHomeDirectory() + "/.claude/CLAUDE.md",
                        message: "OpenCode also reads ~/.claude/CLAUDE.md, so it gets 1.2k tokens twice.", fixID: "opencode-skip-user", fixTitle: "Fix for OpenCode"),
            LintFinding(ruleID: "gitignore-local", severity: .info, path: root + "/CLAUDE.local.md",
                        message: "CLAUDE.local.md isn't in .gitignore.", fixID: "gitignore-local", fixTitle: "Add to .gitignore"),
        ]
    }

    /// Canned results for tools the three screens call, so demo mode works without a daemon.
    static func toolReply(name: String, args: String) -> (ok: Bool, text: String) {
        let obj = (try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? [String: Any] ?? [:]
        switch name {
        case "flow_run":
            let file = (obj["file"] as? String) ?? "flow.yaml"
            if obj["platform"] as? String == "android", file.contains("rest-timer") {
                return (false, "FAILED \(file)\nflow rest-timer: failed (22.4 s)\n  passed launchApp\n  failed assertVisible \"1:30\"\nFailing step: Step 4: assertVisible \"1:30\"")
            }
            return (true, "PASSED \(file)\nflow \((file as NSString).lastPathComponent): passed (41.0 s)")
        case "app_logs":
            return (true, "E RestFormat: seconds not formatted\nW Choreographer: skipped 31 frames")
        case "perf_trace":
            return (true, "Template: time (10 s)\nCPU: 12% avg, 31% peak\nJank: 3 of 600 frames over 16 ms\nTop: RestTimerView.body 18%, RestFormatter.format 6%")
        case "store_capture": return (true, "Wrote 45 files under .joiner/store.")
        case "listing_lint":
            if obj["locale"] as? String == "de-DE" {
                return (true, "Keywords: 41/100 bytes used\nwarning [subtitle/length]: Subtitle is short for the German listing. Fix: use the full 30 characters\nPublishable: yes")
            }
            return (true, "Keywords: 94/100 bytes used\nwarning [subtitle/repeats]: Subtitle repeats \"rest\" from the title. Fix: replace one occurrence\nerror [screenshot/caption]: Screenshot 5 caption in German is too long\ninfo [age-rating/questionnaire]: Age rating questionnaire has new questions\nPublishable: no (1 errors)")
        default: return (true, "OK")
        }
    }
}

private extension InstructionSource {
    func with(load: InstructionLoad, note: String) -> InstructionSource {
        var c = self; c.load = load; c.note = note; return c
    }
}
