import SwiftUI
import AppKit
import JoinerProtocol

/// "Check Finished Work" for a project: whether a verifier checks a coordinator's finished tasks, which
/// one, and the test command JoinerCode runs first (`ProjectVerificationSettings`).
struct ProjectVerificationMenu: View {
    @Environment(AppModel.self) private var model
    let project: Project

    var body: some View {
        let v = project.verification
        let on = v?.enabled != false
        let choice = v?.verifier?.lowercased() ?? "auto"
        Menu("Check Finished Work") {
            item("On", on) { save { $0.enabled = nil } }
            item("Off (finished tasks go to review)", !on) { save { $0.enabled = false } }
            Divider()
            Section("Verifier") {
                item("Automatic (Codex for Claude agents, else Claude)", choice == "auto") { save { $0.verifier = nil } }
                item("Claude", choice == "claude") { save { $0.verifier = "claude" } }
                item("Codex", choice == "codex") { save { $0.verifier = "codex" } }
            }
            .disabled(!on)
            Divider()
            Button(v?.verifyCommand.map { "Test Command: \($0)" } ?? "Set Test Command...") { editCommand() }
                .disabled(!on)
        }
        .help("When on, a task a Coordinator's agent finishes is checked before it counts as done: JoinerCode runs the test command in the agent's checkout, then a model that didn't write the code reads the change.")
    }

    private func item(_ title: String, _ checked: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { if checked { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }

    private func save(_ change: (inout ProjectVerificationSettings) -> Void) {
        var p = project
        var v = p.verification ?? ProjectVerificationSettings()
        change(&v)
        p.verification = v == ProjectVerificationSettings() ? nil : v
        model.send(.upsertProject(p))
    }

    /// A small sheet-free prompt: the menu can't hold a text field.
    private func editCommand() {
        let alert = NSAlert()
        alert.messageText = "Test command for \(project.name)"
        alert.informativeText = "Runs in the agent's checkout, in the build slot, before the verifier reads the change. A failure sends the task back. Leave empty for none."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = project.verification?.verifyCommand ?? ""
        field.placeholderString = "swift test"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        save { $0.verifyCommand = text.isEmpty ? nil : text }
    }
}
