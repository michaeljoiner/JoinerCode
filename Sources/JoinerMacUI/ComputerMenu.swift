import AppKit
import SwiftUI
import JoinerProtocol

/// The computer this window shows, at the top of the sidebar: "Mac mini", or another computer's name
/// tinted blue so typing into the wrong machine is hard to miss. Its menu switches computers, opens one
/// in another window, and adds or removes computers.
struct ComputerMenu: View {
    @Environment(AppModel.self) private var model
    @State private var adding = false
    @State private var computers = RemoteComputers.load()

    /// Only the icon when the name doesn't fit (a narrow sidebar), so it never slides under the traffic lights.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            menu(named: true)
            menu(named: false)
            Color.clear.frame(width: 0, height: 0)   // zoomed out in the narrowest sidebar: widen it to get this back
        }
        .onAppear { computers = RemoteComputers.load() }
        .sheet(isPresented: $adding) {
            AddComputerSheet(existing: computers) { c, switchNow in
                computers.append(c)
                RemoteComputers.save(computers)
                adding = false
                if switchNow { ComputerSwitch.show(c) }
            } onCancel: { adding = false }
        }
    }

    private func menu(named: Bool) -> some View {
        let remote = model.remote
        return Menu {
            Section("Show") {
                pick(nil, title: "This Mac (\(RemoteComputers.localName))")
                ForEach(computers) { c in pick(c, title: c.name) }
            }
            if !computers.isEmpty {
                Menu("Open in New Window") {
                    if remote != nil {
                        Button("This Mac") { ComputerSwitch.openWindow(for: nil) }
                    }
                    ForEach(computers.filter { $0.id != remote?.id }) { c in
                        Button(c.name) { ComputerSwitch.openWindow(for: c) }
                    }
                }
            }
            Divider()
            Button("Add computer…") { adding = true }
            if !computers.isEmpty {
                Menu("Remove") {
                    ForEach(computers.filter { $0.id != remote?.id }) { c in
                        Button(c.name) { remove(c) }
                    }
                }
            }
        } label: {
            HStack(spacing: JC.z(4)) {
                Image(systemName: remote == nil ? "desktopcomputer" : "network")
                if named { Text(remote?.name ?? "This Mac").lineLimit(1) }
            }
            .font(JC.ui(JC.Size.caption, weight: .semibold))
            .foregroundStyle(remote == nil ? JC.secondary : JC.blueInk)
            .padding(.horizontal, JC.z(7)).padding(.vertical, JC.z(3))
            .background(Capsule().fill(remote == nil ? JC.Fill.control : JC.blue))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(remote == nil ? "Showing this Mac. Switch to another computer." : "Showing \(remote!.name) over SSH. Switch computers.")
        .accessibilityLabel(remote?.name ?? "This Mac")
    }

    @ViewBuilder
    private func pick(_ c: RemoteComputer?, title: String) -> some View {
        let shown = c?.id == model.remote?.id
        Button { ComputerSwitch.show(c) } label: {
            if shown { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    private func remove(_ c: RemoteComputer) {
        computers.removeAll { $0.id == c.id }
        RemoteComputers.save(computers)
        try? FileManager.default.removeItem(at: RemoteLink.folder(for: c))
    }
}

/// Name, host, user and key, a line to paste on the other computer, and a test that signs in and finds
/// JoinerCode there.
struct AddComputerSheet: View {
    let existing: [RemoteComputer]
    let onSave: (RemoteComputer, Bool) -> Void
    let onCancel: () -> Void
    @State private var name = ""
    @State private var hostname = ""
    @State private var user = ""
    @State private var key = ""
    @State private var browser = SSHServiceBrowser()
    @State private var testing = false
    @State private var result: (ok: Bool, text: String)?
    @State private var keyNote: String?
    /// Bumped after making a key, so the setup text reads the new .pub file.
    @State private var keyRefresh = 0
    @State private var copied = false

    private var draft: RemoteComputer {
        let n = name.trimmingCharacters(in: .whitespaces)
        let u = user.trimmingCharacters(in: .whitespaces), k = key.trimmingCharacters(in: .whitespaces)
        return RemoteComputer(id: RemoteComputer.makeID(for: n, taken: Set(existing.map(\.id))), name: n,
                              hostname: hostname.trimmingCharacters(in: .whitespaces),
                              user: u.isEmpty ? nil : u, keyPath: k.isEmpty ? nil : k)
    }

    private var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty || hostname.isEmpty { return nil }
        if existing.contains(where: { $0.name.lowercased() == draft.name.lowercased() }) { return "There's already a computer named \(draft.name)." }
        return draft.problem
    }

    private var keyPath: String { key.trimmingCharacters(in: .whitespaces).isEmpty ? BuildHost.defaultKeyPath : key }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add a Computer").font(JC.ui(JC.Size.sheetTitle, weight: .semibold))
                .padding(EdgeInsets(top: JC.Space.xl, leading: JC.Space.xl, bottom: JC.Space.s, trailing: JC.Space.xl))
            Text("Show and drive the agents of another Mac running JoinerCode. They keep running there.")
                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, JC.Space.xl).padding(.bottom, JC.Space.m)
            ScrollView {
                VStack(alignment: .leading, spacing: JC.Space.xl) {
                    found
                    fields
                    setup
                    if let result { resultLine(result) }
                }
                .padding(.horizontal, JC.Space.xl).padding(.bottom, JC.Space.l)
            }
            .scrollIndicators(.automatic)
            Divider().overlay(JC.Fill.hairline)
            footer.padding(.horizontal, JC.Space.xl).padding(.vertical, JC.Space.m)
        }
        .frame(width: JC.z(560), height: JC.z(600))
        .background(JC.surface)
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }

    private var found: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            SectionLabel("On your network")
            if browser.found.isEmpty {
                HStack(spacing: JC.Space.s) {
                    if browser.note == nil { JCSpinner(size: 10) }
                    Text(browser.note ?? "Looking for Macs with Remote Login on. You can also type an address below.")
                        .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ChipFlow(spacing: JC.Space.s) {
                    ForEach(browser.found, id: \.self) { mac in
                        Button {
                            hostname = SSHServiceBrowser.localHostName(for: mac)
                            if name.isEmpty { name = mac.replacingOccurrences(of: "\u{2019}", with: "'") }
                        } label: {
                            Label(mac, systemImage: "desktopcomputer").font(JC.ui(JC.Size.small))
                        }
                        .buttonStyle(RectButtonStyle(kind: .outline, height: 26))
                        .accessibilityLabel("Use \(mac)")
                    }
                }
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            SectionLabel("Computer")
            Grid(alignment: .leading, horizontalSpacing: JC.Space.m, verticalSpacing: JC.Space.s) {
                row("Name") { TextField("Mac mini", text: $name).settingsField() }
                row("Address") { TextField("Sams-Mac-mini.local or 192.168.1.20", text: $hostname).settingsField(mono: true) }
                row("User") { TextField("Same as on this Mac (\(NSUserName()))", text: $user).settingsField(mono: true) }
                row("Key") { TextField("Your usual SSH keys", text: $key).settingsField(mono: true) }
            }
            if let problem {
                Text(problem).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText)
            }
        }
    }

    private func row(_ label: String, @ViewBuilder _ content: () -> some View) -> some View {
        GridRow {
            Text(label).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondaryStrong).gridColumnAlignment(.trailing)
            content()
        }
    }

    @ViewBuilder
    private var setup: some View {
        let pub = keyRefresh >= 0 ? Self.publicKey(at: keyPath) : nil
        VStack(alignment: .leading, spacing: JC.Space.s) {
            SectionLabel("Let this Mac sign in")
            if let pub {
                Text("On the other Mac, turn on Remote Login (System Settings > General > Sharing), then paste this line into its Terminal. Skip this if it already accepts your SSH key.")
                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).fixedSize(horizontal: false, vertical: true)
                let quoted = "'" + pub.replacingOccurrences(of: "'", with: "'\\''") + "'"
                pasteBox("mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo \(quoted) >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys")
            } else {
                JCNotice(icon: "key", tint: JC.amber, title: Text("No JoinerCode key on this Mac yet"),
                         detail: keyNote ?? "Make one, or type the path of a key you already use above.") {
                    Button("Make key") { Task { await makeKey() } }.buttonStyle(RectButtonStyle(kind: .outline, height: 26))
                }
            }
        }
    }

    private func pasteBox(_ line: String) -> some View {
        HStack(alignment: .top, spacing: JC.Space.s) {
            Text(line).font(JC.mono(JC.Size.label)).foregroundStyle(JC.amberCode)
                .textSelection(.enabled).lineLimit(4).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(line, forType: .string)
                copied = true
            }
            .buttonStyle(RectButtonStyle(kind: .outline, height: 24))
            .accessibilityLabel("Copy the line to paste")
        }
        .padding(JC.Space.m)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.inset))
    }

    private func resultLine(_ r: (ok: Bool, text: String)) -> some View {
        HStack(alignment: .top, spacing: JC.Space.s) {
            Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(r.ok ? JC.green : JC.red)
            Text(r.text).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(r.ok ? Color.primary : JC.redText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(JC.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .jcCard()
    }

    private var footer: some View {
        let blocked = name.trimmingCharacters(in: .whitespaces).isEmpty || hostname.isEmpty || problem != nil
        return HStack(spacing: JC.Space.s) {
            Button(testing ? "Testing…" : "Test") { Task { await test() } }
                .settingsButton().disabled(testing || hostname.isEmpty || problem != nil)
            Spacer()
            Button("Cancel", action: onCancel).settingsButton().keyboardShortcut(.cancelAction)
            Button("Add") { onSave(draft, false) }.settingsButton().disabled(blocked)
            Button("Add and Show") { onSave(draft, true) }
                .settingsPrimaryButton().keyboardShortcut(.defaultAction).disabled(blocked)
        }
    }

    private func test() async {
        testing = true; result = nil
        let c = draft
        switch await RemoteLink.readRemote(c) {
        case .success: result = (true, "Signed in to \(c.name) and found JoinerCode there.")
        case .failure(let f): result = (false, f.message)
        }
        testing = false
    }

    private func makeKey() async {
        let path = RemoteLink.expand(keyPath)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let r = await RemoteLink.run(["/usr/bin/ssh-keygen", "-t", "ed25519", "-N", "", "-C", "joinercode", "-f", path], timeout: 30)
        keyNote = r.code == 0 ? nil : "ssh-keygen failed: " + String(r.err.suffix(200))
        keyRefresh += 1
    }

    static func publicKey(at keyPath: String) -> String? {
        guard let s = try? String(contentsOfFile: RemoteLink.expand(keyPath) + ".pub", encoding: .utf8) else { return nil }
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.hasPrefix("ssh-") || line.hasPrefix("ecdsa-") ? line : nil
    }
}
