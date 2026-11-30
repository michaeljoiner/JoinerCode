import SwiftUI
import AppKit
import Network
import SystemConfiguration
import JoinerProtocol

/// Settings > Resources > Build Macs: other Macs that run builds and tests over SSH when this Mac's build
/// slot is busy. The list is `<supportRoot>/build-hosts.json` (`BuildHostsFile`), which joinerd and
/// `joiner remote` read too; health comes from joinerd (`build_hosts`), the only side that holds the SSH
/// connections.
struct BuildMacsCard: View {
    @Environment(AppModel.self) private var model
    private let url: URL
    @State private var file: BuildHostsFile
    @State private var health: [String: BuildHostHealth] = [:]
    @State private var checking: Set<String> = []
    @State private var adding = false

    static var defaultURL: URL {
        BuildHostsFile.url(supportRoot: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/JoinerCode"))
    }

    init(url: URL = BuildMacsCard.defaultURL) {
        self.url = url
        _file = State(initialValue: BuildHostsFile.load(from: url))
    }

    var body: some View {
        SettingsCard("Build Macs", footer: "Other Macs on your network that run builds and tests over SSH. When this Mac's build slot is busy and a build Mac is free, agents are told they can run the job there; nothing moves on its own. Each build Mac runs one job at a time. Archives, signing, simulators and devices stay on this Mac.") {
            if file.hosts.isEmpty && !adding {
                Text("No build Macs yet.").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
            }
            ForEach(file.hosts) { h in hostRow(h) }
            if adding {
                BuildMacAddForm(existing: Set(file.hosts.map { $0.name.lowercased() })) { host in
                    file.upsert(host)
                    save()
                    adding = false
                    Task { await check(host.name) }
                } onCancel: { adding = false }
            } else {
                SettingsRow(title: "Add a build Mac", subtitle: "Pick one found on your network or type its name.") {
                    Button("Add") { adding = true }.settingsButton()
                }
            }
            BuildMacSetupRow(keyPath: file.hosts.first?.resolvedKeyPath ?? BuildHost.defaultKeyPath)
        }
        .task { await refresh(force: false) }
    }

    private func hostRow(_ h: BuildHost) -> some View {
        let state = health[h.name]
        var subtitle = h.address + " · " + (checking.contains(h.name) ? "Checking..." : state?.summary ?? "Not checked yet")
        if let state, state.reachable, !state.blockers.isEmpty { subtitle += ". Not used now: " + state.blockers.joined(separator: ", ") }
        if let w = state?.warnings, !w.isEmpty { subtitle += ". " + w.joined(separator: "; ") }
        return SettingsRow(title: h.name, subtitle: subtitle) {
            HStack(spacing: 8) {
                Button("Test") { Task { await check(h.name) } }
                    .settingsButton().disabled(checking.contains(h.name))
                    .help("Connect now and check Xcode, disk, memory, power and heat")
                Toggle(h.name, isOn: Binding(get: { h.enabled }, set: { on in
                    var changed = h
                    changed.enabled = on
                    file.upsert(changed)
                    save()
                })).labelsHidden().toggleStyle(.switch).controlSize(.small).help("Offer this Mac to agents")
                SettingsIconButton(symbol: "minus", help: "Remove \(h.name)") {
                    file.remove(named: h.name)
                    health[h.name] = nil
                    save()
                }
            }
        }
    }

    private func save() {
        try? file.write(to: url)
    }

    private struct Row: Decodable { var host: BuildHost; var health: BuildHostHealth? }

    private func refresh(force: Bool) async {
        guard !file.hosts.isEmpty else { return }
        let r = await model.tools.call("build_hosts", ["json": true, "refresh": force], timeout: .seconds(60))
        apply(r)
    }

    private func check(_ name: String) async {
        checking.insert(name)
        defer { checking.remove(name) }
        let r = await model.tools.call("build_hosts", ["json": true, "refresh": true, "host": name], timeout: .seconds(60))
        apply(r)
    }

    private func apply(_ r: ToolReply) {
        guard r.ok, let rows = try? JoinerWire.decoder.decode([Row].self, from: Data(r.text.utf8)) else { return }
        for row in rows { if let h = row.health { health[row.host.name] = h } }
    }
}

/// Name, host, user and key, with Macs offering SSH on the network listed to pick from.
struct BuildMacAddForm: View {
    let existing: Set<String>
    let onAdd: (BuildHost) -> Void
    let onCancel: () -> Void
    @State private var name = ""
    @State private var hostname = ""
    @State private var user = ""
    @State private var key = ""
    @State private var browser = SSHServiceBrowser()

    private var draft: BuildHost {
        BuildHost(name: name.trimmingCharacters(in: .whitespaces), hostname: hostname.trimmingCharacters(in: .whitespaces),
                  user: user.trimmingCharacters(in: .whitespaces).isEmpty ? nil : user.trimmingCharacters(in: .whitespaces),
                  keyPath: key.trimmingCharacters(in: .whitespaces).isEmpty ? nil : key.trimmingCharacters(in: .whitespaces))
    }

    private var problem: String? {
        if name.isEmpty || hostname.isEmpty { return nil }
        if existing.contains(draft.name.lowercased()) { return "A build Mac named \(draft.name) is already in the list." }
        return draft.validationProblem
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !browser.found.isEmpty {
                Text("On your network").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                ForEach(browser.found, id: \.self) { mac in
                    HStack {
                        Text(mac).font(JC.ui(JC.Size.body))
                        Spacer()
                        Button("Use") {
                            hostname = SSHServiceBrowser.localHostName(for: mac)
                            if name.isEmpty { name = SSHServiceBrowser.shortName(for: mac) }
                        }.settingsButton()
                    }
                }
            } else if let note = browser.note {
                Text(note).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            } else {
                Text("Looking for Macs with Remote Login on...").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
            HStack(spacing: 8) {
                TextField("Name (mini)", text: $name).settingsField(width: 120)
                TextField("Host (Sams-Mac-mini.local)", text: $hostname).settingsField(width: 250)
            }
            HStack(spacing: 8) {
                TextField("User (\(NSUserName()))", text: $user).settingsField(width: 120)
                TextField("Key (\(BuildHost.defaultKeyPath))", text: $key).settingsField(width: 250, mono: true)
            }
            if let problem {
                Text(problem).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText)
            }
            HStack(spacing: 8) {
                Button("Add") { onAdd(draft) }
                    .settingsPrimaryButton()
                    .disabled(name.isEmpty || hostname.isEmpty || problem != nil)
                Button("Cancel", action: onCancel).settingsButton()
            }
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }
}

/// What to do on the build Mac: turn on Remote Login and add this Mac's public key, as a line to copy.
struct BuildMacSetupRow: View {
    let keyPath: String
    @State private var copied = false

    private var expandedKey: String {
        keyPath.hasPrefix("~/") ? NSHomeDirectory() + "/" + keyPath.dropFirst(2) : keyPath
    }

    /// Only the public half is read.
    private var publicKey: String? {
        guard let s = try? String(contentsOfFile: expandedKey + ".pub", encoding: .utf8) else { return nil }
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return line.hasPrefix("ssh-") || line.hasPrefix("ecdsa-") ? line : nil
    }

    private var snippet: String {
        if let key = publicKey {
            let quoted = "'" + key.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo \(quoted) >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
        }
        return "ssh-keygen -t ed25519 -N '' -C joinercode-build -f \(keyPath)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(publicKey == nil ? "Set up: no key at \(keyPath) yet. Make one on this Mac in Terminal, then come back here."
                 : "Set up: on the build Mac, turn on Remote Login (System Settings > General > Sharing), then run this in its Terminal. It lets this Mac sign in with its JoinerCode key only.")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 8) {
                Text(snippet).font(JC.mono(JC.Size.small)).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(snippet, forType: .string)
                    copied = true
                }.settingsButton()
            }
            Text("A lid-closed MacBook only stays awake on power with sleep turned off: run sudo pmset -a disablesleep 1 on it, or keep a display attached.")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Macs advertising SSH (`_ssh._tcp`, which Remote Login publishes) on the local network. Event driven:
/// NWBrowser reports changes; it runs only while the add form is open.
@MainActor @Observable
final class SSHServiceBrowser {
    private(set) var found: [String] = []
    private(set) var note: String?
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: nil), using: .tcp)
        // This Mac's own Remote Login, if on, is left out. (SCDynamicStore: no DNS lookup, unlike Host.current().)
        let me = SCDynamicStoreCopyComputerName(nil, nil) as String?
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = Set(results.compactMap { r -> String? in
                if case .service(let name, _, _, _) = r.endpoint, name != me { return name }
                return nil
            }).sorted()
            Task { @MainActor in self?.found = names }
        }
        b.stateUpdateHandler = { [weak self] state in
            let message: String? = switch state {
            case .failed(let e), .waiting(let e): "Can't look for Macs on the network (\(e.localizedDescription)). Type the host name instead."
            default: nil
            }
            Task { @MainActor in self?.note = message }
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    /// "Sam’s Mac mini" becomes "Sams-Mac-mini.local", the way macOS derives its local name.
    nonisolated static func localHostName(for computerName: String) -> String {
        var out = ""
        for c in computerName {
            if c.isASCII && (c.isLetter || c.isNumber) { out.append(c) } else if c == " " || c == "-" || c == "_" { out.append("-") }
        }
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-")) + ".local"
    }

    /// A short name for the list: the last word ("mini"), lowercased.
    nonisolated static func shortName(for computerName: String) -> String {
        let words = localHostName(for: computerName).dropLast(6).split(separator: "-")
        return String((words.last ?? "mac").lowercased().prefix(32))
    }
}
