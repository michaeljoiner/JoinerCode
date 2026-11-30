import SwiftUI
import JoinerProtocol

extension AndroidScreenHub {
    @MainActor private static var activityWired = false

    /// Streams decode only while the app can be seen (frontmost, or a device window is open, and not
    /// covered). Wired the first time a view asks for a stream.
    func wireAppActivity() {
        guard !Self.activityWired else { return }
        Self.activityWired = true
        setVisible(AppActivity.shared.isActive)
        AppActivity.shared.observe { AndroidScreenHub.shared.setVisible($0) }
    }
}

/// Fold states set from the panel, per device, since the emulator console has no query for the current one.
@MainActor
enum AndroidPostureMemory {
    static var current: [String: AndroidPosture] = [:]
}

/// The Android buttons in a device tile: a fold menu for foldable AVDs, and a menu with the keys a phone
/// has (Back, Recent apps, Power, volume) plus shutting the emulator down. Keys go over the live stream
/// when there is one, else through the emu_key tool.
struct AndroidTileControls: View {
    @Environment(AppModel.self) private var model
    let lease: DeviceLease
    let flash: (String) -> Void
    let nudge: () -> Void
    @State private var avd: AndroidAVD?
    @State private var posture: AndroidPosture?

    var body: some View {
        HStack(spacing: 2) {
            if let avd, avd.foldable, !avd.postures.isEmpty { postureMenu(avd) }
            keysMenu
        }
        .task(id: lease.id) { await loadAVD() }
    }

    private var isEmulator: Bool { lease.id.hasPrefix("avd:") || lease.id.hasPrefix("emulator-") }

    private func loadAVD() async {
        let id = lease.id
        let found = await AndroidTooling.avd(forDevice: id, name: lease.name)
        avd = found
        // What the device says beats what the panel last set, which beats the boot posture.
        posture = AndroidScreenHub.shared.stream(for: id)?.posture ?? AndroidPostureMemory.current[id] ?? found?.bootPosture
        if found?.foldable == true, let real = await AndroidTooling.devicePosture(device: id) { posture = real }
    }

    private func postureMenu(_ avd: AndroidAVD) -> some View {
        Menu {
            ForEach(avd.postures, id: \.self) { p in
                Button { setPosture(p) } label: {
                    if p == posture { Label(p.title, systemImage: "checkmark") } else { Text(p.title) }
                }
            }
        } label: {
            Image(systemName: "rectangle.split.2x1").font(JC.ui(12.5)).frame(width: 28, height: 28)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(QuietButtonStyle())
        .fixedSize()
        .help(posture.map { "Fold: \($0.title.lowercased()). Open or close" } ?? "Open or close")
        .accessibilityLabel("Fold")
    }

    private var keysMenu: some View {
        Menu {
            Button("Back") { press(.back) }
            Button("Recent apps") { press(.appSwitch) }
            Divider()
            Button("Power") { press(.power) }
            Button("Volume up") { press(.volumeUp) }
            Button("Volume down") { press(.volumeDown) }
            if isEmulator {
                Divider()
                Button("Shut down emulator") { shutDown() }
            }
        } label: {
            Image(systemName: "ellipsis").font(JC.ui(12.5)).frame(width: 28, height: 28)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(QuietButtonStyle())
        .fixedSize()
        .help("Back, recent apps, power and volume")
        .accessibilityLabel("More buttons")
    }

    private func press(_ key: AndroidKey) {
        if let s = AndroidScreenHub.shared.stream(for: lease.id), s.press(key) { nudge(); return }
        Task {
            let r = await model.tools.call("emu_key", ["serial": lease.id, "key": String(key.rawValue)], timeout: .seconds(20))
            if !r.ok { flash(r.text) }
            nudge()
        }
    }

    private func setPosture(_ p: AndroidPosture) {
        let id = lease.id
        Task {
            flash("Folding to \(p.title.lowercased())")
            let problem = await AndroidTooling.setPosture(p, device: id)
            let real = await AndroidTooling.devicePosture(device: id)
            AndroidScreenHub.shared.stream(for: id)?.notePosture(real ?? (problem == nil ? p : nil))
            if let real { posture = real }
            if let problem { flash(problem); return }
            flash("\(p.title)")
            AndroidPostureMemory.current[id] = p
            posture = p
            nudge()
        }
    }

    private func shutDown() {
        Task {
            let r = await model.tools.call("emu_shutdown", ["serial": lease.id], timeout: .seconds(90))
            flash(r.text)
        }
    }
}

/// Starts an existing AVD without a window, through the emu_boot tool, so it takes a device lease like
/// any other boot and the device limit holds. The saved quickboot snapshot is loaded when there is one
/// and never written over. Shown in the Devices header while a slot is free.
struct AndroidStartMenu: View {
    @Environment(AppModel.self) private var model
    let running: [DeviceLease]
    @State private var avds: [AndroidAVD] = []
    @State private var starting: String?
    @State private var status: String?
    @State private var statusTask: Task<Void, Never>?

    private var available: [AndroidAVD] {
        avds.filter { a in !running.contains { $0.platform == .android && ($0.id == "avd:" + a.name || $0.name == a.name) } }
    }

    var body: some View {
        HStack(spacing: 6) {
            if let status {
                Text(status).font(JC.ui(11)).foregroundStyle(JC.secondary).lineLimit(1).truncationMode(.tail)
                    .help(status)
            }
            if !available.isEmpty || starting != nil {
                Menu {
                    ForEach(available) { avd in
                        Button(avd.foldable ? "\(avd.displayName) (foldable)" : avd.displayName) { start(avd) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if starting != nil { JCSpinner(size: 10) }
                        else { Image(systemName: "plus").font(JC.ui(10.5, weight: .bold)) }
                        Text("Android").font(JC.ui(11, weight: .semibold))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .background(Capsule().fill(JC.Fill.control))
                    .contentShape(Capsule())
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(starting != nil)
                .help(starting.map { "Starting \($0)" } ?? "Start an Android emulator (no window)")
                .accessibilityLabel("Start an Android emulator")
            }
        }
        .task { avds = await AndroidTooling.listAVDs() }
    }

    private func start(_ avd: AndroidAVD) {
        starting = avd.displayName
        show("Starting \(avd.displayName). This takes up to a minute.", for: nil)
        Task {
            let r = await model.tools.call("emu_boot", ["avd": avd.name, "headless": true, "saveSnapshot": false], timeout: .seconds(420))
            starting = nil
            show(r.ok ? "\(avd.displayName) is running." : (r.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Could not start \(avd.displayName)."),
                 for: .seconds(r.ok ? 4 : 12))
        }
    }

    private func show(_ text: String, for duration: Duration?) {
        status = text
        statusTask?.cancel()
        guard let duration else { return }
        statusTask = Task {
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { status = nil }
        }
    }
}
