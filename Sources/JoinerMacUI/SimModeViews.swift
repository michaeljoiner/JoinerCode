import SwiftUI
import AppKit
import JoinerProtocol

// Slim and stock simulators in the Devices panel. A slim simulator runs without the background services
// apps rarely need (simslim), so it uses about a third of the memory. The daemon decides which mode a
// boot gets; here the owner sees it, switches a booted simulator, and edits the project's setting.

enum SimModeText {
    static let installCommand = "brew install mobai-app/tap/simslim"

    static func gb(_ bytes: UInt64) -> String { String(format: "%.1f GB", Double(bytes) / 1_073_741_824) }

    /// "Slim · 0.8 GB" or "Stock · 2.6 GB"; nil when the daemon doesn't know.
    static func chip(_ lease: DeviceLease) -> String? {
        guard lease.platform == .ios, let mode = lease.simMode else { return nil }
        return mode.capitalized + (lease.memoryBytes.map { " · " + gb($0) } ?? "")
    }

    static func kept(_ lease: DeviceLease) -> String {
        guard lease.simMode == "slim" else { return "All services on." }
        let k = lease.keptCategories ?? []
        return k.isEmpty ? "Every optional service is off." : "Keeps " + k.joined(separator: ", ") + " on."
    }

    static func help(_ lease: DeviceLease) -> String {
        let when = lease.memoryMeasuredAt.map { " Measured " + $0.formatted(date: .omitted, time: .shortened) + "." } ?? ""
        return (lease.simMode == "slim"
            ? "Slim: simslim turned off the services apps rarely need. Push, StoreKit, iCloud, widgets and Siri work only when kept on. "
            : "Stock: every service runs, as Simulator.app boots it. ") + kept(lease) + when
    }
}

/// Slim and Stock choices for one booted simulator, with a confirmation because a switch reboots it.
struct SimModeMenuItems: View {
    @Environment(AppModel.self) private var model
    let lease: DeviceLease
    var report: (String) -> Void = { _ in }

    var body: some View {
        let mode = lease.simMode
        Section("Services") {
            item("Slim", checked: mode == "slim") { switchTo("slim") }
            item("Stock", checked: mode == "stock") { switchTo("stock") }
            Text(SimModeText.kept(lease))
        }
    }

    private func item(_ title: String, checked: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { if checked { Label(title, systemImage: "checkmark") } else { Text(title) } }
            .disabled(checked)
    }

    private func switchTo(_ mode: String) {
        let alert = NSAlert()
        alert.messageText = "Switch \(lease.name) to \(mode)?"
        alert.informativeText = mode == "slim"
            ? "The simulator reboots, which takes about 10 seconds. Apps and their data stay. Push, StoreKit, iCloud, widgets and Siri stop working unless the project needs them."
            : "The simulator reboots, which takes about 10 seconds. Apps and their data stay. It then uses about three times the memory."
        alert.addButton(withTitle: "Switch and Reboot")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        report("Switching to \(mode)...")
        Task {
            let r = await model.tools.call("sim_mode", ["udid": lease.id, "mode": mode], timeout: .seconds(120))
            report(r.ok ? (r.text.split(separator: "\n").first.map(String.init) ?? "Done.") : r.text)
        }
    }
}

/// The small "Slim · 0.8 GB" label under a simulator tile; a click opens the switch.
struct SimModeChip: View {
    let lease: DeviceLease
    var report: (String) -> Void

    var body: some View {
        if let text = SimModeText.chip(lease) {
            Menu {
                SimModeMenuItems(lease: lease, report: report)
            } label: {
                Text(text)
                    .font(JC.ui(JC.Size.footnote, weight: .medium)).monospacedDigit()
                    .foregroundStyle(lease.simMode == "slim" ? JC.greenText : JC.secondaryStrong)
                    .padding(.horizontal, 7).frame(height: 18)
                    .background(Capsule().fill(JC.Fill.control))
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .help(SimModeText.help(lease))
            .accessibilityLabel("\(lease.simMode ?? "") simulator, switch mode")
        }
    }
}

/// What the Devices header says about simslim: missing (with the install command), or the memory the
/// devices use against the budget, plus the project's simulator setting.
struct SimSlimHeader: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var showSettings = false
    @State private var showDisk = false
    @State private var copied = false

    var body: some View {
        let s = model.store.system
        if s?.simslimInstalled == false {
            HStack(spacing: 6) {
                Text("simslim is not installed, so simulators run stock and two devices fit at once.")
                    .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(copied ? "Copied" : "Copy install command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(SimModeText.installCommand, forType: .string)
                    copied = true
                }
                .buttonStyle(.plain)
                .font(JC.ui(JC.Size.caption, weight: .medium)).foregroundStyle(JC.blueText)
                .fixedSize()
                .help(SimModeText.installCommand)
            }
        } else if s?.simslimInstalled == true {
            // Labels when they fit, icons with tooltips when not, and the buttons under the memory line
            // in the narrowest panel. Nothing wraps or runs off the edge.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { memory(s); Spacer(minLength: 6); buttons(titled: true) }
                HStack(spacing: 6) { memory(s); Spacer(minLength: 6); buttons(titled: false) }
                VStack(alignment: .leading, spacing: 4) { memory(s); HStack(spacing: 6) { buttons(titled: false) } }
            }
        }
    }

    @ViewBuilder private func memory(_ s: SystemSnapshot?) -> some View {
        if let used = s?.devicesMemoryBytes, let budget = s?.deviceMemoryBudgetBytes, used > 0 {
            Text("Devices use \(SimModeText.gb(used)) of \(SimModeText.gb(budget))")
                .font(JC.ui(JC.Size.caption)).monospacedDigit().foregroundStyle(JC.secondary)
                .lineLimit(1).fixedSize()
                .help("Simulators and emulators are admitted by measured memory while they fit in this budget, at most five.")
        }
    }

    @ViewBuilder private func buttons(titled: Bool) -> some View {
        headerButton("Reclaim space", symbol: "externaldrive", titled: titled,
                     help: "Reclaim space: clear caches, logs and temporary files on shut-down simulators") { showDisk.toggle() }
            .popover(isPresented: $showDisk, arrowEdge: .bottom) { SimDiskView() }
        headerButton("Simulators", symbol: "slider.horizontal.3", titled: titled,
                     help: "Simulators: slim or stock for \(project.name)") { showSettings.toggle() }
            .popover(isPresented: $showSettings, arrowEdge: .bottom) { SimProjectSettingsView(project: project) }
    }

    private func headerButton(_ title: String, symbol: String, titled: Bool, help: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if titled {
                    Label(title, systemImage: symbol).lineLimit(1)
                } else {
                    Image(systemName: symbol).frame(width: 22, height: 18).contentShape(Rectangle())
                }
            }
            .font(JC.ui(JC.Size.caption, weight: .medium))
        }
        .buttonStyle(.plain).foregroundStyle(JC.secondaryStrong)
        .fixedSize()
        .help(help)
        .accessibilityLabel(title)
    }
}

/// The project's simulator setting (Auto, Always slim, Always stock) and its needs, read and saved
/// through the daemon's sim_mode tool, which also derives the needs from the project's files.
struct SimProjectSettingsView: View {
    @Environment(AppModel.self) private var model
    let project: Project
    @State private var setting = "auto"
    @State private var needs: Set<String> = []
    @State private var derived: [String: [String]] = [:]
    @State private var known: [(id: String, title: String)] = []
    @State private var plan: String?
    @State private var loading = true
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Simulators for \(project.name)").font(JC.ui(JC.Size.heading, weight: .semibold))
            Picker("Mode", selection: Binding(get: { setting }, set: { setting = $0; save(["setting": $0]) })) {
                Text("Auto").tag("auto")
                Text("Always slim").tag("slim")
                Text("Always stock").tag("stock")
            }
            .pickerStyle(.segmented).labelsHidden()
            Text("Auto boots slim and keeps on what the app needs. App Store screenshots always use stock.")
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Text("What the app needs").font(JC.ui(JC.Size.label, weight: .semibold))
            if loading {
                JCSpinner(size: 14)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(known, id: \.id) { n in
                        Toggle(isOn: Binding(get: { needs.contains(n.id) }, set: { on in
                            if on { needs.insert(n.id) } else { needs.remove(n.id) }
                            save(["needs": Array(needs).sorted()])
                        })) {
                            HStack(spacing: 6) {
                                Text(n.title).font(JC.ui(JC.Size.bodySmall))
                                if let files = derived[n.id] {
                                    Text("found").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
                                        .help("Found in " + files.prefix(3).joined(separator: ", "))
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
            }
            if let plan { Text(plan).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondaryStrong).fixedSize(horizontal: false, vertical: true) }
            if let problem { Text(problem).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.redText).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(16)
        .frame(width: 340)
        .task { await load([:]) }
    }

    private func save(_ extra: [String: any Sendable]) { Task { await load(extra) } }

    private func load(_ extra: [String: any Sendable]) async {
        var args: [String: any Sendable] = ["project": project.rootPath, "json": true]
        for (k, v) in extra { args[k] = v }
        let r = await model.tools.call("sim_mode", args, timeout: .seconds(60))
        loading = false
        guard r.ok, let obj = (try? JSONSerialization.jsonObject(with: Data(r.text.utf8))) as? [String: Any] else {
            problem = r.ok ? "Could not read the simulator settings." : r.text
            return
        }
        problem = nil
        setting = obj["setting"] as? String ?? "auto"
        needs = Set(obj["needs"] as? [String] ?? [])
        derived = Dictionary((obj["derived"] as? [[String: Any]] ?? []).compactMap { d in
            (d["id"] as? String).map { ($0, d["evidence"] as? [String] ?? []) }
        }, uniquingKeysWith: { a, _ in a })
        known = (obj["knownNeeds"] as? [[String: Any]] ?? []).compactMap { k in
            guard let id = k["id"] as? String else { return nil }
            return (id, k["title"] as? String ?? id)
        }
        if let p = obj["plan"] as? [String: Any], let mode = p["mode"] as? String {
            let keep = p["keep"] as? [String] ?? []
            plan = "Next boot: \(mode)" + (keep.isEmpty ? "" : ", keeping " + keep.joined(separator: ", ")) + "."
        }
    }
}

/// Reclaim space: what simslim could free on each shut-down simulator (caches, logs and temporary files;
/// read-only to measure), and a clean of the chosen ones after the owner confirms. Booted and leased
/// simulators are never cleaned.
struct SimDiskView: View {
    @Environment(AppModel.self) private var model

    struct Row: Identifiable, Equatable {
        var id: String
        var name: String
        var safeBytes: Int64
        var totalBytes: Int64
    }

    @State private var rows: [Row] = []
    @State private var chosen: Set<String> = []
    @State private var loading = true
    @State private var cleaning = false
    @State private var message: String?

    static let minimumBytes: Int64 = 100_000_000

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Reclaim space").font(JC.ui(JC.Size.heading, weight: .semibold))
            Text("Clears caches, logs and temporary files on shut-down simulators. Apps, their data and settings stay. Old logs are gone for good.")
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
            if loading {
                HStack(spacing: 6) {
                    JCSpinner(size: 14)
                    Text("Measuring simulators...").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                }
            } else if rows.isEmpty {
                Text("Nothing to clear.").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rows) { r in
                            Toggle(isOn: Binding(get: { chosen.contains(r.id) }, set: { on in
                                if on { chosen.insert(r.id) } else { chosen.remove(r.id) }
                            })) {
                                HStack {
                                    Text(r.name).font(JC.ui(JC.Size.bodySmall)).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(SimDiskView.gb(r.safeBytes)).font(JC.ui(JC.Size.bodySmall)).monospacedDigit()
                                        .foregroundStyle(JC.secondaryStrong)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .help("\(SimDiskView.gb(r.totalBytes)) on disk in all")
                        }
                    }
                }
                .frame(maxHeight: 260)
                HStack {
                    Text("\(SimDiskView.gb(selectedBytes)) from \(chosen.count) simulators")
                        .font(JC.ui(JC.Size.caption)).monospacedDigit().foregroundStyle(JC.secondary)
                    Spacer()
                    Button(cleaning ? "Cleaning..." : "Clean") { confirm() }
                        .disabled(chosen.isEmpty || cleaning)
                }
            }
            if let message {
                Text(message).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondaryStrong).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 360)
        .task { await load() }
    }

    private var selectedBytes: Int64 { rows.filter { chosen.contains($0.id) }.reduce(0) { $0 + $1.safeBytes } }

    static func gb(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }

    static func rows(fromPlanJSON text: String) -> [Row] {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return [] }
        return (obj["simulators"] as? [[String: Any]] ?? []).compactMap { d in
            guard let id = d["udid"] as? String else { return nil }
            let safe = (d["safeBytes"] as? NSNumber)?.int64Value ?? 0
            guard safe > 0 else { return nil }
            return Row(id: id, name: d["name"] as? String ?? id, safeBytes: safe, totalBytes: (d["totalBytes"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    private func load() async {
        loading = true
        let r = await model.tools.call("sim_mode", ["disk": "plan", "json": true], timeout: .seconds(600))
        loading = false
        guard r.ok else { message = r.text; return }
        rows = Self.rows(fromPlanJSON: r.text)
        chosen = Set(rows.filter { $0.safeBytes >= Self.minimumBytes }.map(\.id))
    }

    private func confirm() {
        let alert = NSAlert()
        alert.messageText = "Clear \(SimDiskView.gb(selectedBytes)) from \(chosen.count) simulators?"
        alert.informativeText = "Caches, logs and temporary files are deleted for good. Apps, their data and settings stay. Simulators that boot meanwhile are skipped."
        alert.addButton(withTitle: "Clean")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        cleaning = true
        let udids = rows.map(\.id).filter(chosen.contains)
        Task {
            let r = await model.tools.call("sim_mode", ["disk": "clean", "udids": udids], timeout: .seconds(1800))
            cleaning = false
            message = r.text
            await load()
        }
    }
}
