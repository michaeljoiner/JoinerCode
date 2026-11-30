import SwiftUI
import JoinerProtocol

extension BuildHostEditor: Identifiable {}

/// Add or edit a build computer: pick one found on the network or type its address, paste one line on
/// it so this Mac can sign in, then test.
struct BuildHostEditorSheet: View {
    @Bindable var editor: BuildHostEditor
    /// Found on the network (add only); nil in snapshots.
    var browser: SSHServiceBrowser?
    let saved: (BuildHost) -> Void
    let remove: (String) -> Void
    let done: () -> Void

    @State private var confirmRemove = false
    @State private var copiedLine: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(editor.isEditing ? "Edit \(editor.name)" : "Add a Build Computer").font(JC.ui(JC.Size.sheetTitle, weight: .semibold))
                .padding(EdgeInsets(top: JC.Space.xl, leading: JC.Space.xl, bottom: JC.Space.m, trailing: JC.Space.xl))
            ScrollView {
                VStack(alignment: .leading, spacing: JC.Space.xl) {
                    if !editor.isEditing { found }
                    fields
                    keyStep
                    testStep
                }
                .padding(.horizontal, JC.Space.xl).padding(.bottom, JC.Space.l)
            }
            .scrollIndicators(.automatic)
            Divider().overlay(JC.Fill.hairline)
            footer.padding(.horizontal, JC.Space.xl).padding(.vertical, JC.Space.m)
        }
        .frame(width: JC.z(600), height: JC.z(680))
        .background(JC.surface)
        .task { await editor.loadKey() }
        .onAppear { if !editor.isEditing { browser?.start() } }
        .onDisappear { browser?.stop() }
        .confirmationDialog("Remove \(editor.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { remove(editor.name); done() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Agents stop sending builds to \(editor.name). Its mirrors and this Mac's key stay on it until you delete them there.")
        }
    }

    // MARK: Found on the network

    private var found: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            SectionLabel("On your network")
            let names = browser?.found ?? []
            if names.isEmpty {
                HStack(spacing: JC.Space.s) {
                    if browser?.note == nil { JCSpinner(size: 10) }
                    Text(browser?.note ?? "Looking for computers with Remote Login or an SSH server on. You can also type an address below.")
                        .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ChipFlow(spacing: JC.Space.s) {
                    ForEach(names, id: \.self) { n in
                        Button { editor.use(found: n) } label: {
                            Label(n, systemImage: "desktopcomputer").font(JC.ui(JC.Size.small))
                        }
                        .buttonStyle(RectButtonStyle(kind: .outline, height: 26))
                        .accessibilityLabel("Use \(n)")
                    }
                }
            }
        }
    }

    // MARK: Fields

    private var fields: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            SectionLabel("Computer")
            Grid(alignment: .leading, horizontalSpacing: JC.Space.m, verticalSpacing: JC.Space.s) {
                row("Name") {
                    TextField("mini", text: $editor.name).settingsField().disabled(editor.isEditing)
                        .help(editor.isEditing ? "The name can't change. Remove the computer and add it again to rename it." : "What agents and lists call it")
                }
                row("Address") { TextField("mini.local or 192.168.1.20", text: $editor.hostname).settingsField(mono: true) }
                row("User") { TextField("Same as on this Mac", text: $editor.user).settingsField(mono: true) }
                row("Port") { TextField("22", text: $editor.port).settingsField(width: 90, mono: true) }
                row("Remote folder") { TextField(BuildHost.defaultRemoteRoot, text: $editor.remoteRoot).settingsField(mono: true) }
                row("Key") { TextField(BuildHost.defaultKeyPath, text: $editor.keyPath).settingsField(mono: true) }
                row("Type") {
                    Picker("Type", selection: $editor.os) {
                        ForEach(HostOS.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("Sets how the line below is worded. JoinerCode finds out for itself when it signs in.")
                }
                if editor.os == .windows {
                    row("Account") {
                        Picker("Account", selection: $editor.windowsAdmin) {
                            Text("Administrator").tag(true)
                            Text("Standard user").tag(false)
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                }
            }
            if let p = editor.problem {
                Text(p).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText)
            }
        }
    }

    private func row(_ label: String, @ViewBuilder _ content: () -> some View) -> some View {
        GridRow {
            Text(label).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondaryStrong).gridColumnAlignment(.trailing)
            content()
        }
    }

    // MARK: Key

    private var keyStep: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            SectionLabel("Let this Mac sign in")
            switch editor.key {
            case .idle, .loading:
                HStack(spacing: JC.Space.s) {
                    JCSpinner(size: 10)
                    Text("Making this Mac's build key…").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                }
            case .failed(let message):
                JCNotice(icon: "key", tint: JC.amber, title: Text("No key yet"), detail: message) {
                    Button("Try Again") { Task { await editor.loadKey() } }.buttonStyle(RectButtonStyle(kind: .outline, height: 26))
                }
            case .ready:
                if editor.os == .windows {
                    Text("If the PC has no SSH server yet, run this first in PowerShell as administrator:")
                        .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).fixedSize(horizontal: false, vertical: true)
                    pasteBox(BuildHostKeyLine.windowsServerLine, label: "Copy the SSH server line")
                }
                Text(BuildHostKeyLine.instructions(os: editor.os, windowsAdmin: editor.windowsAdmin))
                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).fixedSize(horizontal: false, vertical: true)
                if let line = editor.pasteLine { pasteBox(line, label: "Copy the line to paste") }
            }
        }
    }

    private func pasteBox(_ line: String, label: String) -> some View {
        HStack(alignment: .top, spacing: JC.Space.s) {
            Text(line).font(JC.mono(JC.Size.label)).foregroundStyle(JC.amberCode)
                .textSelection(.enabled).lineLimit(4).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button(copiedLine == line ? "Copied" : "Copy") {
                copyToPasteboard(line)
                copiedLine = line
            }
            .buttonStyle(RectButtonStyle(kind: .outline, height: 24))
            .accessibilityLabel(label)
        }
        .padding(JC.Space.m)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.inset))
    }

    // MARK: Test

    private var testStep: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            HStack {
                SectionLabel("Test")
                Spacer()
                if let passed = editor.testPassed {
                    Text(passed ? "Ready for builds" : "Not ready yet").font(JC.ui(JC.Size.label, weight: .medium))
                        .foregroundStyle(passed ? JC.greenText : JC.amberText)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(editor.shownSteps) { s in stepRow(s) }
            }
            .padding(JC.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .jcCard()
            if let e = editor.testError {
                Text(e).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func stepRow(_ s: BuildHostCheckStep) -> some View {
        let ran = editor.steps != nil
        return HStack(alignment: .top, spacing: JC.Space.s) {
            Group {
                if editor.testing { JCSpinner(size: 10) }
                else if !ran { Image(systemName: "circle").foregroundStyle(JC.secondary.opacity(0.6)) }
                else if s.ok { Image(systemName: "checkmark.circle.fill").foregroundStyle(JC.green) }
                else { Image(systemName: "xmark.circle.fill").foregroundStyle(JC.red) }
            }
            .font(JC.ui(JC.Size.small)).frame(width: JC.z(16))
            VStack(alignment: .leading, spacing: 1) {
                Text(s.title).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(ran || editor.testing ? Color.primary : JC.secondary)
                if let d = s.detail, ran {
                    Text(d).font(JC.ui(JC.Size.label)).foregroundStyle(s.ok ? JC.secondary : JC.redText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(s.title): \(!ran ? (editor.testing ? "checking" : "not run") : s.ok ? "passed" : "failed")")
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: JC.Space.s) {
            if editor.isEditing {
                Button("Remove…") { confirmRemove = true }.settingsDestructiveButton()
            }
            if let e = editor.saveError {
                Text(e).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText).lineLimit(2)
            }
            Spacer()
            Button("Close", action: done).settingsButton().keyboardShortcut(.cancelAction)
            Button(editor.testing ? "Testing…" : "Test") {
                Task {
                    await editor.test()
                    if let h = editor.savedHost { saved(h) }
                }
            }
            .settingsButton()
            .disabled(!editor.canSave && editor.savedHost == nil || editor.testing)
            Button(editor.saving ? "Saving…" : "Save") {
                Task {
                    if let h = await editor.save() { saved(h); done() }
                }
            }
            .settingsPrimaryButton()
            .keyboardShortcut(.defaultAction)
            .disabled(!editor.canSave || !editor.dirty)
        }
    }
}
