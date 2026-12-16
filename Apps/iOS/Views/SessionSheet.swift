import SwiftUI
import JoinerProtocol
import JoinerCore

/// The agent "..." menu's Session settings on one sheet: model and effort, and the permission mode
/// when the agent's driver has modes. A running agent restarts with a new model once it's idle.
struct SessionSheet: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    var sessionID: SessionID

    var body: some View {
        NavigationStack {
            List {
                if let store = computer?.store, let s = store.session(sessionID) {
                    let h = store.harnesses.first { $0.id == s.harnessID }
                    Section {
                        if let models = h?.models, !models.isEmpty {
                            Picker("Model", selection: Binding(get: { s.model }, set: { set(s, model: $0, effort: s.effort) })) {
                                Text("Default").tag(String?.none)
                                ForEach(models) { Text($0.label).tag(Optional($0.id)) }
                            }
                            .tint(QI.textMuted).hairlineRow()
                        }
                        if let levels = h?.effortLevels, !levels.isEmpty {
                            Picker("Effort", selection: Binding(get: { s.effort }, set: { set(s, model: s.model, effort: $0) })) {
                                Text("Default").tag(String?.none)
                                ForEach(levels, id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                            }
                            .tint(QI.textMuted).hairlineRow()
                        }
                        if (h?.models ?? []).isEmpty, (h?.effortLevels ?? []).isEmpty {
                            Text("This agent has no model choices.").foregroundStyle(QI.textMuted).hairlineRow()
                        } else if SessionPresentation.isRunning(s) {
                            Text("A new model takes effect when the agent is idle.")
                                .font(QI.Typo.secondary).foregroundStyle(QI.textMuted).hairlineRow()
                        }
                    } header: { SectionLabel("Model and effort") }

                    if let modes = Self.permissionModes(s, store: store), computer?.link.isReadOnly != true {
                        Section {
                            Picker("Mode", selection: Binding(get: { s.permissionMode ?? "" }, set: { m in
                                Task { await computer?.run(.setPermissionMode(sessionID: s.id, mode: m)) }
                            })) {
                                ForEach(modes, id: \.self) { Text(permissionModeLabel($0)).tag($0) }
                            }
                            .tint(QI.textMuted).hairlineRow()
                        } header: { SectionLabel("Permissions") }
                    }
                } else {
                    Text("This agent is gone.").foregroundStyle(QI.textMuted).hairlineRow()
                }
            }
            .hairlineList()
            .navigationTitle("Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(QI.bg)
    }

    /// The modes the session's driver offers, when the daemon takes the command. Nil hides Permissions.
    static func permissionModes(_ s: Session, store: ClientStore) -> [String]? {
        guard let modes = s.driverCapabilities?.permissionModes, !modes.isEmpty,
              store.supports(DaemonFeature.permissionModes, evidence: true) else { return nil }
        return modes
    }

    private func set(_ s: Session, model m: String?, effort: String?) {
        ModelPreference.save(m, effort: effort, for: s.harnessID, role: s.role)
        Task { await computer?.run(.setSessionModel(id: s.id, model: m, effort: effort)) }
    }
}
