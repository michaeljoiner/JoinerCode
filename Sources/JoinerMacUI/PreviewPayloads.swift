import Foundation
import JoinerProtocol

/// Reply payloads for request/reply commands in `--demo` mode (diffs, instruction stacks, side
/// questions). Each screen's work adds its own cases here.
enum PreviewPayloads {
    static func payload(for command: Command, state: FullState) -> String? {
        switch command {
        case .sideQuestion:
            return json(["answer": "It matches the Pixel layout at 1:1 density and keeps the Skip button above the fold on the 6.1\" iPhone."])
        case .instructionStack(let projectID, let harnessID, let accountID):
            return json(StudioDemo.stack(projectID: projectID, harnessID: harnessID, accountID: accountID, state: state))
        case .lintInstructions(let projectID):
            return json(StudioDemo.lint(state: state, projectID: projectID))
        case .listChanges(let id): return json(ChangesDemo.files(for: id))
        case .fileDiff(_, let path): return json(["diff": ChangesDemo.diff(for: path)])
        case .readableTurns(let id, let after):
            guard let s = state.sessions.first(where: { $0.id == id }) else { return nil }
            let turns = ReaderDemo.turns(for: s)
            // The first page carries the conversation; later asks have nothing new.
            return json(ReadableTurnsPage(available: true, turns: after == nil ? turns : [], cursor: turns.last?.id,
                                          hasEarlier: after == nil ? false : nil))
        case .listPages: return json(ShowcaseDemo.pages(state.sessions))
        case .readPage(let id, let version): return json(ShowcaseDemo.content(id, version: version))
        default: return nil
        }
    }

    static func json<T: Encodable>(_ value: T) -> String? {
        (try? JoinerWire.encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Demo conversations for the Reader (`--demo`). Demo agents run in terminals, as real ones do.
enum ReaderDemo {
    static func turns(for s: Session) -> [ReadableTurn] {
        let start = s.startedAt
        func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }
        func owner(_ n: Int, _ text: String) -> ReadableTurn { ReadableTurn(id: "\(s.id)-\(n)", kind: .owner, text: text, at: at(Double(n))) }
        func agent(_ n: Int, _ text: String) -> ReadableTurn { ReadableTurn(id: "\(s.id)-\(n)", kind: .agent, text: text, at: at(Double(n))) }
        func tool(_ n: Int, _ name: String, _ text: String, failed: Bool = false) -> ReadableTurn {
            ReadableTurn(id: "\(s.id)-\(n)", kind: .tool, text: text, failed: failed, at: at(Double(n)), tool: name)
        }
        switch s.id {
        case "ios-widget":
            return [
                owner(0, "Add a home screen widget that shows today's open tasks."),
                agent(1, "I'll start with the timeline provider, then the small and medium layouts."),
                tool(2, "Read", "Read TaskStore.swift"),
                tool(3, "Read", "Read Info.plist"),
                tool(4, "Edit", "Edited WidgetTimeline.swift"),
                agent(5, "The timeline refreshes every 30 minutes and when the app saves a task. Next: the medium layout, which lists up to four tasks with their due times."),
                ReadableTurn(id: "\(s.id)-6", kind: .agent, text: "Writing the medium layout now. It reuses the row view from the task list so",
                             at: at(6), streaming: true),
            ]
        case "plan":
            return [
                owner(0, "Plan the settings rework: five tabs instead of seven, nothing removed."),
                tool(1, "Read", "Read SettingsView.swift"),
                tool(2, "Grep", "Searched for settingsPage"),
                agent(3, "Every card has a home on the new tabs. One choice is yours: notifications can live on General as a single switch, with the details on Advanced, or stay together on one tab."),
            ]
        case "spike-old":
            return [
                owner(0, "Try the new image cache behind a flag and measure scroll performance."),
                agent(1, "Starting with a baseline run of the scroll benchmark."),
                tool(2, "Bash", "Ran swift test --filter ScrollBenchmark", failed: true),
            ]
        case "sync-fix":
            return [
                owner(0, "Sync drops edits made while offline. Find out why and fix it."),
                tool(1, "Read", "Read SyncEngine.swift"),
                tool(2, "Edit", "Edited SyncEngine.swift"),
                agent(3, "Offline edits were queued with the server's clock, so the merge treated them as older than the copy on the server. They now carry the device's edit time. I'd like to check it on the simulator."),
            ]
        default:
            return [
                owner(0, "Pick up where we left off on \(s.title.lowercased())."),
                tool(1, "Read", "Read the project's notes"),
                agent(2, s.state == .done ? "Done. The changes are in Changes, and the tests pass." : "Working on it."),
            ]
        }
    }
}
