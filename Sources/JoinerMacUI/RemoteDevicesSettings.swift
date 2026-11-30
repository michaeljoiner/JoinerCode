import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import UniformTypeIdentifiers
import JoinerProtocol

// Settings > Devices: the Mac's tailnet status, pairing a phone, the paired device list and the
// Apple Push Notifications key. The pairing payload holds a secret: it only ever goes into the
// QR image, never into text, logs or URLs.

// MARK: APNs key files

enum APNsFiles {
    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("JoinerCode/remote", isDirectory: true)
    }
    static var config: URL { folder.appendingPathComponent("apns.json") }
    static var key: URL { folder.appendingPathComponent("AuthKey.p8") }
    /// The iPhone app's bundle ID, from JCPushTopic in the Mac app's Info.plist (JC_BUNDLE_PREFIX in
    /// Config/Signing.xcconfig).
    static let topic = Bundle.main.object(forInfoDictionaryKey: "JCPushTopic") as? String ?? "com.example.joinercode"

    struct Config: Codable { var keyID: String; var teamID: String; var topic: String; var environment: String }

    static func installed() -> Config? {
        guard FileManager.default.fileExists(atPath: key.path),
              let data = try? Data(contentsOf: config) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data)
    }

    /// True when the file starts with the PEM private key header. Reads only the first bytes.
    static func looksLikeP8(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 64)) ?? Data()
        return String(decoding: head, as: UTF8.self).hasPrefix("-----BEGIN PRIVATE KEY-----")
    }

    static func save(keyFile: URL, config c: Config) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let data = try Data(contentsOf: keyFile)
        try data.write(to: key, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let json = try JSONEncoder().encode(c)
        try json.write(to: config, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    }

    static func remove() {
        try? FileManager.default.removeItem(at: key)
        try? FileManager.default.removeItem(at: config)
    }
}

// MARK: QR

enum QRCode {
    /// Black modules on a white tile. Scaled by whole pixels with no smoothing so it stays crisp.
    static func image(for text: String, side: CGFloat = 232) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let raw = f.outputImage else { return nil }
        let modules = raw.extent.width
        let scale = max(1, floor(side / modules))
        let scaled = raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

// MARK: Page

struct DevicesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var network: RemoteNetworkStatus?
    /// The daemon only broadcasts `.devices` when the list changes, so the page asks once on open
    /// (the reply carries the list) and then follows the events.
    @State private var devices: [DeviceInfo]?
    @State private var offerOpen = false
    @State private var revokeTarget: DeviceInfo?
    @State private var confirmRevokeAll = false

    var body: some View {
        let store = model.store
        let list = devices ?? store.devices
        SettingsPage(title: "Devices") {
            SettingsCard("Tailscale") { tailscaleRow }

            SettingsCard("Phones", footer: "Your phone talks to this Mac over Tailscale. Nothing goes through a server we run.") {
                // Shown whatever the network state: it's about the paired devices file, not the tailnet.
                if let problem = (network ?? store.remoteNetwork)?.deviceFileProblem {
                    HStack(alignment: .top, spacing: 8) {
                        Dot(color: JC.red, size: 8).padding(.top, 5)
                        Text(problem).font(JC.ui(JC.Size.body)).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                ForEach(list) { d in DeviceRow(device: d) { revokeTarget = d } }
                if list.isEmpty {
                    Text("No phones paired yet.").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                }
                HStack(spacing: 8) {
                    Button { offerOpen = true } label: { Label("Add phone", systemImage: "plus") }
                        .settingsPrimaryButton()
                    Spacer()
                    if !list.isEmpty {
                        Button("Revoke all devices") { confirmRevokeAll = true }.settingsDestructiveButton()
                    }
                }
            }

            APNsSection()
        }
        .task { await refreshNetwork() }
        .task { await loadDevices() }
        .onChange(of: store.remoteNetwork) { _, now in if let now { network = now } }
        .onChange(of: store.devices) { _, now in devices = now }
        .onAppear {
            // Demo only: `--demo-autopair` opens the Add phone sheet; the fake phone scans two seconds later.
            if model.isDemo && CommandLine.arguments.contains("--demo-autopair") { offerOpen = true }
        }
        .sheet(isPresented: Binding(get: { offerOpen || !store.pairingRequests.isEmpty }, set: { if !$0 { offerOpen = false } })) {
            PairingSheet(close: { offerOpen = false })
                .environment(model)
        }
        .onChange(of: store.pairingRequests.isEmpty) { old, now in
            // A pairing finished or was rejected: the offer is used up either way.
            if !old && now { offerOpen = false; Task { await loadDevices() } }
        }
        .confirmationDialog("Revoke this device?", isPresented: Binding(get: { revokeTarget != nil }, set: { if !$0 { revokeTarget = nil } }),
                            titleVisibility: .visible, presenting: revokeTarget) { d in
            Button("Revoke \(d.name)", role: .destructive) { model.send(.revokeDevice(id: d.id)) }
        } message: { d in
            Text("\(d.name) is disconnected now and has to be paired again to come back.")
        }
        .confirmationDialog("Revoke all devices?", isPresented: $confirmRevokeAll, titleVisibility: .visible) {
            Button("Revoke all", role: .destructive) { model.send(.revokeDevice(id: nil)) }
        } message: {
            Text("Every paired phone is disconnected now and has to be paired again.")
        }
    }

    private func loadDevices() async {
        if model.isDemo { return }
        if let list = try? await model.store.request(.listDevices, as: [DeviceInfo].self) { devices = list }
    }

    @ViewBuilder private var tailscaleRow: some View {
        let status = network ?? model.store.remoteNetwork
        switch status?.state {
        case nil, .starting?:
            HStack(spacing: 8) {
                JCSpinner(size: 14)
                Text(status?.message ?? "Starting the Tailscale connection").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
            }
        case .running?:
            HStack(spacing: 8) {
                Dot(color: JC.green, size: 8)
                Text(runningText(status)).font(JC.ui(JC.Size.body)).foregroundStyle(JC.greenText).textSelection(.enabled)
                Spacer()
                Button("Refresh") { Task { await refreshNetwork() } }.settingsButton()
            }
        case .needsLogin?:
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Dot(color: JC.amber, size: 8).padding(.top, 5)
                    Text("Sign in to Tailscale so your phone can reach this Mac.").font(JC.ui(JC.Size.body))
                }
                HStack {
                    Button("Sign in…") { openLogin(status?.loginURL) }.settingsPrimaryButton().disabled(status?.loginURL == nil)
                    Button("Check again") { Task { await refreshNetwork() } }.settingsButton()
                }
                Text("JoinerCode connects to your tailnet by itself. The Tailscale app isn't needed on this Mac.")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
        case .failed?:
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Dot(color: JC.red, size: 8).padding(.top, 5)
                    Text(status?.message ?? "Tailscale could not start.").font(JC.ui(JC.Size.body))
                }
                Button("Try again") { Task { await refreshNetwork() } }.settingsButton()
            }
        }
    }

    private func runningText(_ s: RemoteNetworkStatus?) -> String {
        let name = s?.dnsName?.split(separator: ".").first.map(String.init) ?? "joinercode-mac"
        let ip = s?.addresses.first { !$0.contains(":") } ?? s?.addresses.first
        return "Connected to your tailnet as \(name)" + (ip.map { " (\($0))" } ?? "")
    }

    private func refreshNetwork() async {
        if model.isDemo {
            network = RemoteNetworkStatus(state: .running, dnsName: "joinercode-mac.tail1234.ts.net", addresses: ["100.101.102.103"])
            return
        }
        if let s = try? await model.store.request(.remoteNetworkStatus, as: RemoteNetworkStatus.self) { network = s }
    }

    private func openLogin(_ url: String?) {
        guard let url, let u = URL(string: url), u.scheme == "https" else { return }
        NSWorkspace.shared.open(u)
    }
}

private struct DeviceRow: View {
    @Environment(AppModel.self) private var model
    let device: DeviceInfo
    let revoke: () -> Void
    /// The switch's position while the daemon applies it; nil follows the device list.
    @State private var pendingReadOnly: Bool?
    @State private var failure: String?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "iphone").font(JC.ui(JC.Size.sheetTitle)).foregroundStyle(JC.secondaryStrong).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name).font(JC.ui(JC.Size.body))
                    Dot(color: device.online ? JC.green : JC.secondary.opacity(0.5), size: 7)
                        .help(device.online ? "Connected now" : "Offline")
                }
                Text(detail).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                if let failure {
                    Text(failure).font(JC.ui(JC.Size.label)).foregroundStyle(JC.redText).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Toggle("Watch only", isOn: Binding(get: { pendingReadOnly ?? device.readOnly }, set: { setReadOnly($0) }))
                .toggleStyle(.switch).controlSize(.small).font(JC.ui(JC.Size.small))
                .disabled(pendingReadOnly != nil)
                .help("A watch-only phone can see sessions but can't send messages, answer prompts or change anything.")
            Button("Revoke", action: revoke).settingsDestructiveButton()
        }
    }

    private func setReadOnly(_ on: Bool) {
        guard pendingReadOnly == nil, on != device.readOnly else { return }
        pendingReadOnly = on; failure = nil
        Task {
            defer { pendingReadOnly = nil }
            do { _ = try await model.store.request(.setDeviceReadOnly(id: device.id, readOnly: on)) }
            catch { failure = "Could not change watch-only: \(error.localizedDescription)" }
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let m = device.model, !m.isEmpty { parts.append(m) }
        if device.online { parts.append("Online") }
        else if let seen = device.lastSeenAt { parts.append("Seen " + Self.relative.localizedString(for: seen, relativeTo: .now)) }
        else { parts.append("Never connected") }
        if let a = device.lastAddress, !a.isEmpty { parts.append(a) }
        return parts.joined(separator: " · ")
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .full; return f
    }()
}

// MARK: Pairing sheet

private struct PairingSheet: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void

    private enum OfferState { case loading, ready(PairingOffer, NSImage?), failed(String) }
    @State private var offer = OfferState.loading
    @State private var generation = 0

    var body: some View {
        Group {
            if let request = model.store.pairingRequests.first {
                confirm(request)
            } else {
                offerView
            }
        }
        .padding(24)
        .frame(width: 400)
        .background(Color(hex: "#15161c"))
        .task(id: generation) { await makeOffer() }
    }

    // Offer with QR.
    private var offerView: some View {
        VStack(spacing: 14) {
            Text("Add phone").font(.title2.weight(.semibold))
            switch offer {
            case .loading:
                JCSpinner(size: 26).frame(height: 232)
            case .failed(let message):
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(JC.amber)
                    Text(message).multilineTextAlignment(.center)
                    Button("Try again") { generation += 1 }.settingsButton()
                }
                .frame(minHeight: 160)
            case .ready(let o, let image):
                ready(o, image)
            }
            HStack { Spacer(); Button("Done") { close() }.settingsButton().keyboardShortcut(.cancelAction) }
        }
    }

    private func ready(_ o: PairingOffer, _ image: NSImage?) -> some View {
        VStack(spacing: 12) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let left = o.expiresAt.timeIntervalSince(ctx.date)
                VStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(.white)
                        if let image {
                            Image(nsImage: image).interpolation(.none).resizable().scaledToFit().padding(14)
                        }
                        if left <= 0 {
                            RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(.black.opacity(0.82))
                            Text("Expired").font(.headline).foregroundStyle(.white)
                        }
                    }
                    .frame(width: 260, height: 260)
                    if left > 0 {
                        Text("Expires in \(Self.clock(left))").font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
                    } else {
                        Button("Generate a new code") { generation += 1 }.settingsPrimaryButton().keyboardShortcut(.defaultAction)
                    }
                }
            }
            Text("Open JoinerCode on your phone and scan this code.").multilineTextAlignment(.center)
            if !o.reachableRemotely {
                Text("Tailscale isn't up, so your phone can only pair while Tailscale is running on this Mac.")
                    .font(.callout).foregroundStyle(JC.amberText).multilineTextAlignment(.center)
            }
            VStack(spacing: 3) {
                Text("Mac fingerprint  \(o.macFingerprint)").font(.system(.caption, design: .monospaced))
                if !o.hosts.isEmpty {
                    Text(o.hosts.joined(separator: " · ") + " : \(o.port)").font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    // Confirmation for a phone that scanned.
    private func confirm(_ r: PairingRequest) -> some View {
        VStack(spacing: 14) {
            Text("Pair this phone?").font(.title2.weight(.semibold))
            VStack(spacing: 2) {
                Text(r.deviceName).font(.headline)
                if let m = r.model { Text(m).font(.caption).foregroundStyle(.secondary) }
            }
            Text(Self.grouped(r.code))
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 20).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(Color.white.opacity(0.08)))
                .textSelection(.disabled)
            Text("Check that your phone shows the same code.").foregroundStyle(.secondary)
            HStack {
                Button("Reject", role: .cancel) { model.send(.confirmPairing(requestID: r.id, accept: false)) }
                    .settingsButton()
                Button("Pair") { model.send(.confirmPairing(requestID: r.id, accept: true)) }
                    .settingsPrimaryButton()
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func makeOffer() async {
        offer = .loading
        do {
            let o = try await model.store.request(.createPairingOffer, as: PairingOffer.self)
            offer = .ready(o, QRCode.image(for: o.qrPayload))
        } catch {
            offer = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    private static func clock(_ s: TimeInterval) -> String {
        let t = Int(max(0, s).rounded(.up))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    static func grouped(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return code.prefix(3) + " " + code.suffix(3)
    }
}

// MARK: Notifications key

private struct APNsSection: View {
    @Environment(AppModel.self) private var model
    @State private var installed: APNsFiles.Config?
    @State private var keyID = ""
    @State private var teamID = ""
    @State private var environment = "development"
    @State private var keyFile: URL?
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        SettingsCard("Notifications", footer: "Push notifications reach your iPhone through Apple, so they need an Apple Push Notifications key. Use Development for apps installed from Xcode and Production for TestFlight or the App Store. The key stays on this Mac.") {
            if let installed {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(JC.green)
                    Text("Key installed (ID \(installed.keyID))").font(JC.ui(JC.Size.body))
                    Text(installed.environment.capitalized).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    Spacer()
                    Button("Remove") {
                        if !model.isDemo { APNsFiles.remove() }
                        self.installed = nil; keyFile = nil; message = nil
                    }
                    .settingsDestructiveButton()
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    Dot(color: JC.amber, size: 8).padding(.top, 5)
                    Text("Notifications to your phone are off: APNs isn't set up. Live Activities and alerts only update while the app is open.")
                        .font(JC.ui(JC.Size.body))
                }
                SettingsRow(title: "Key ID") {
                    TextField("Key ID", text: $keyID, prompt: Text("ABC123DEFG")).labelsHidden().settingsField(width: 200, mono: true)
                }
                SettingsRow(title: "Team ID") {
                    TextField("Team ID", text: $teamID, prompt: Text("1A2B3C4D5E")).labelsHidden().settingsField(width: 200, mono: true)
                }
                SettingsRow(title: "Key file") {
                    HStack(spacing: 10) {
                        Text(keyFile?.lastPathComponent ?? "None chosen").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                        Button("Choose .p8 key…", action: choose).settingsButton()
                    }
                }
                SettingsRow(title: "Environment") {
                    Picker("Environment", selection: $environment) {
                        Text("Development").tag("development")
                        Text("Production").tag("production")
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 220)
                }
                SettingsRow(title: "Bundle ID") {
                    Text(APNsFiles.topic).font(JC.mono(JC.Size.bodySmall)).foregroundStyle(JC.secondaryStrong).textSelection(.enabled)
                }
                HStack(spacing: 10) {
                    if let message {
                        Text(message).font(JC.ui(JC.Size.label)).foregroundStyle(failed ? JC.redText : JC.secondary)
                    }
                    Spacer()
                    Button("Save", action: save).settingsPrimaryButton().disabled(!canSave).opacity(canSave ? 1 : 0.5)
                }
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    Text("1. Go to developer.apple.com, then Certificates, Identifiers & Profiles, then Keys.")
                    Text("2. Press +, name it, and tick Apple Push Notifications service.")
                    Text("3. Download the .p8 file. Apple lets you download it once, so keep a copy.")
                    Text("4. Note the Key ID shown on the key's page.")
                    Text("5. Your Team ID is under Membership details.")
                }
                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary).padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text("How to get a key").font(JC.ui(JC.Size.body))
            }
        }
        .onAppear { installed = model.isDemo ? nil : APNsFiles.installed() }
    }

    private var canSave: Bool {
        keyFile != nil && !keyID.trimmingCharacters(in: .whitespaces).isEmpty && !teamID.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "p8") ?? .data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose the AuthKey .p8 file from Apple."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard APNsFiles.looksLikeP8(url) else {
            keyFile = nil; failed = true; message = "That file isn't an Apple private key."; return
        }
        keyFile = url; message = nil
        // AuthKey_ABC123DEFG.p8 carries the Key ID in its name.
        let name = url.deletingPathExtension().lastPathComponent
        if keyID.isEmpty, name.hasPrefix("AuthKey_") { keyID = String(name.dropFirst("AuthKey_".count)) }
    }

    private func save() {
        guard let keyFile else { return }
        let cfg = APNsFiles.Config(keyID: keyID.trimmingCharacters(in: .whitespaces),
                                   teamID: teamID.trimmingCharacters(in: .whitespaces),
                                   topic: APNsFiles.topic, environment: environment)
        do {
            if !model.isDemo { try APNsFiles.save(keyFile: keyFile, config: cfg) }
            installed = cfg; message = nil; failed = false
        } catch {
            failed = true; message = "Couldn't save the key: \(error.localizedDescription)"
        }
    }
}
