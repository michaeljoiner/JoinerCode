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
        default: return nil
        }
    }

    static func json<T: Encodable>(_ value: T) -> String? {
        (try? JoinerWire.encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}
