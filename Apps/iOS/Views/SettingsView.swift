import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(JC.readerSerifKey) private var readerSerif = false
    @AppStorage(TerminalFont.key) private var terminalSize = TerminalFont.defaultSize

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.computers) { c in
                        NavigationLink { ComputerSettingsView(computerID: c.id) } label: { ComputerRow(computer: c) }
                            .hairlineRow()
                    }
                    .onMove { model.moveComputers(fromOffsets: $0, toOffset: $1) }
                    .moveDisabled(model.computers.count < 2)
                    Button { model.addComputer() } label: {
                        Label("Add computer", systemImage: "plus")
                    }
                    .tint(JC.accent).hairlineRow()
                } header: {
                    HStack {
                        SectionLabel("Computers")
                        Spacer()
                        if model.computers.count > 1 {
                            EditButton().font(.footnote).tint(JC.accent)
                        }
                    }
                }

                Section {
                    Toggle("Notifications", isOn: Binding(
                        get: { model.notificationsAllowed },
                        set: { on in
                            if on { Task { await model.enableNotifications() } }
                            else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }))
                        .tint(JC.accent).hairlineRow()
                    ForEach(NotificationSounds.Kind.allCases) { kind in
                        NavigationLink { SoundPickerView(kind: kind) } label: {
                            HStack {
                                Text("\(kind.title) sound").foregroundStyle(JC.text)
                                Spacer()
                                Text(NotificationSounds.current(kind).name).foregroundStyle(JC.text2)
                            }
                        }
                        .hairlineRow()
                    }
                    Text("Allow from the lock screen only for low-risk commands; everything else needs Face ID.")
                        .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
                } header: { SectionLabel("Notifications") }

                Section {
                    Picker("Font for replies", selection: $readerSerif) {
                        Text("New York").tag(true)
                        Text("SF Pro").tag(false)
                    }
                    .tint(JC.accent).hairlineRow()
                    Text("How agent replies read in the Reader. Your messages stay in SF Pro.")
                        .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
                } header: { SectionLabel("Reading") }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Terminal text size")
                            Spacer()
                            Text("\(Int(TerminalFont.clamped(terminalSize))) pt").foregroundStyle(JC.text2).monospacedDigit()
                        }
                        Slider(value: $terminalSize, in: TerminalFont.range, step: 1).tint(JC.accent)
                            .accessibilityLabel("Terminal text size")
                        Text("$ claude --resume")
                            .font(.system(size: CGFloat(TerminalFont.clamped(terminalSize)), design: .monospaced))
                            .foregroundStyle(TerminalMirror.foreground)
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10).background(TerminalMirror.background, in: RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous))
                    }
                    .hairlineRow()
                    Button("Reset to \(Int(TerminalFont.defaultSize)) pt") { terminalSize = TerminalFont.defaultSize }
                        .tint(JC.accent).disabled(TerminalFont.clamped(terminalSize) == TerminalFont.defaultSize).hairlineRow()
                    Text("You can also pinch the terminal. The computer's terminal size doesn't change.")
                        .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
                } header: { SectionLabel("Terminal") }

                Section {
                    Toggle("Face ID on open", isOn: Binding(get: { model.faceIDOnOpen }, set: { model.faceIDOnOpen = $0 }))
                        .tint(JC.accent).hairlineRow()
                } header: { SectionLabel("Security") }

                Section {
                    row("Version", Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    Text("Keys stay on this iPhone. Terminal output is never saved.")
                        .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
                } header: { SectionLabel("About") }
            }
            .hairlineList()
            .screenTitle("Settings")
            .task { await model.refreshNotificationStatus() }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(JC.text); Spacer(); Text(v).foregroundStyle(JC.text2) }
            .accessibilityElement(children: .combine)
            .hairlineRow()
    }
}

/// A paired computer in the Settings list: glyph, name and connection dot.
private struct ComputerRow: View {
    var computer: Computer

    var body: some View {
        HStack(spacing: 10) {
            ComputerGlyph(kind: computer.kind)
                .frame(width: 22)
            Text(computer.name).foregroundStyle(JC.text).lineLimit(1)
            Spacer()
            if !computer.notificationsOn {
                Image(systemName: "bell.slash").font(.footnote).foregroundStyle(JC.text2)
                    .accessibilityLabel("Notifications off")
            }
            // Color only when something is wrong.
            if computer.isReachable {
                Text("Connected").font(QI.Typo.secondary).foregroundStyle(QI.textMuted)
            } else {
                Circle().fill(QI.error).frame(width: QI.Metric.markDot, height: QI.Metric.markDot)
                    .accessibilityLabel("Unreachable")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One computer's settings: its name on this phone, its notifications, and forgetting it.
struct ComputerSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var computerID: String
    @State private var name = ""
    @State private var confirmForget = false
    @FocusState private var naming: Bool

    var body: some View {
        let computer = model.computers.first { $0.id == computerID }
        List {
            if let computer {
                // What was the computer tab: health, simulators, usage and build computers.
                ComputerStatusSections().environment(computer)
                Section {
                    TextField(computer.link.macName, text: $name)
                        .focused($naming)
                        .submitLabel(.done)
                        .onSubmit { model.rename(computerID, to: name) }
                        .hairlineRow()
                } header: { SectionLabel("Name on this iPhone") }

                Section {
                    Toggle("Notifications", isOn: Binding(
                        get: { computer.notificationsOn },
                        set: { model.setNotifications(computerID, $0) }))
                        .tint(JC.accent).hairlineRow()
                    Text(computer.notificationsOn
                         ? "Requests from \(computer.name) alert you."
                         : "Requests from \(computer.name) still show in the Inbox, without a sound or banner.")
                        .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
                } header: { SectionLabel("Notifications") }

                Section {
                    row("Kind", computer.kind == .mac ? "Mac" : computer.kind == .windows ? "Windows PC" : "Linux")
                    row("Address", computer.link.address)
                    row("Status", computer.isReachable ? "Connected" : "Unreachable")
                } header: { SectionLabel("Connection") }

                Section {
                    Button("Forget this computer", role: .destructive) { confirmForget = true }.hairlineRow()
                }
            }
        }
        .hairlineList()
        .refreshable { await computer?.reconnect() }
        .navigationTitle(computer.map(ComputerTitle.of) ?? "Computer")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { name = computer?.name ?? "" }
        .onChange(of: naming) { _, focused in if !focused { model.rename(computerID, to: name) } }
        .onDisappear { model.rename(computerID, to: name) }
        .confirmationDialog("Forget \(computer?.name ?? "this computer")?", isPresented: $confirmForget,
                            titleVisibility: .visible) {
            Button("Forget", role: .destructive) {
                dismiss()
                model.forget(computerID)
            }
        } message: {
            Text("This iPhone stops connecting to it. To connect again, scan a new code on that computer.")
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(JC.text); Spacer(); Text(v).foregroundStyle(JC.text2).lineLimit(1) }
            .accessibilityElement(children: .combine)
            .hairlineRow()
    }
}
