import SwiftUI
import JoinerProtocol
import JoinerTerminal

/// A command from a chat session's message box that needs Claude's own terminal screen (`/usage`,
/// `/login`, `/config`): run in a fresh `claude` on the agent's account, in the agent's folder, in a
/// sheet over the chat. The agent's conversation is not touched.
struct ReaderCommandRun: Identifiable, Equatable {
    let id = UUID()
    /// "/usage", shown in the header.
    var title: String
    /// What follows `claude`: `["/usage"]`, `["auth", "login"]`.
    var arguments: [String]
    /// The account's folder (`CLAUDE_CONFIG_DIR`); nil runs Claude's default.
    var configDir: String?
    var accountLabel: String?
    var cwd: String

    /// The surface's command: a login shell, so `claude` is found where the user's terminal finds it.
    var argv: [String] { ["/bin/zsh", "-lc", "exec claude \"$@\"", "claude"] + arguments }

    var environment: [String: String] {
        var env: [String: String] = [:]
        if let configDir, !configDir.isEmpty { env["CLAUDE_CONFIG_DIR"] = configDir }
        return env
    }

    /// What the sheet says under the title.
    var hint: String {
        switch arguments.first {
        case "auth" where arguments.dropFirst().first == "login":
            "Claude opens your browser to sign in. Finish there, then close this."
        case "auth":
            "Signs this account out. Agents on it stop working until you sign in again."
        default:
            "A separate Claude on this agent's account. Press Esc in it to leave a screen, then close this."
        }
    }
}

struct ReaderCommandPanel: View {
    let run: ReaderCommandRun
    let close: () -> Void
    @State private var finished = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: JC.z(8)) {
                Image(systemName: "terminal").foregroundStyle(QI.textMuted)
                Text(run.title).font(QI.Typo.rowStrong).foregroundStyle(QI.text)
                if let a = run.accountLabel { Text(a).font(QI.Typo.secondary).foregroundStyle(QI.textMuted) }
                Spacer(minLength: JC.z(8))
                if finished { Text("Finished").font(QI.Typo.chip).foregroundStyle(QI.textMuted) }
                Button("Close", action: close).keyboardShortcut("w", modifiers: .command)
            }
            .padding(.horizontal, JC.z(14)).padding(.top, JC.z(12))
            Text(run.hint)
                .font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
                .padding(.horizontal, JC.z(14)).padding(.top, JC.z(4)).padding(.bottom, JC.z(10))
            TerminalView(sessionID: "command-" + run.id.uuidString, attachCommand: run.argv)
                .environment(run.environment)
                .workingDirectory(run.cwd)
                .onExit { finished = true }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 720, idealWidth: 820, minHeight: 440, idealHeight: 540)
        .background(QI.panel)
    }
}
