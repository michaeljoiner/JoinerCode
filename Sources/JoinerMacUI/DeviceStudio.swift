import SwiftUI
import AppKit
import JoinerProtocol

/// Results and text the Devices tabs keep while the panel is open, so switching tabs loses nothing.
@MainActor
@Observable
final class DeviceStudioState {
    struct FlowOutcome: Equatable {
        var passed: Bool
        var detail: String
        var failingStep: String?
        var screenshot: String?
        var when: Date
    }
    var flowResults: [String: [DevicePlatform: FlowOutcome]] = [:]
    var running: Set<String> = []
    var maestroHelp: String?
    var selectedFailure: String?

    var shots: [StoreShot] = []
    var plan: StorePlanInfo?
    var scanned = false
    var capturing = false
    var captureStatus: String?

    var logs = ""
    var logsBusy = false
    var perf = ""
    var perfBusy = false

    static func key(_ file: String, _ platform: DevicePlatform) -> String { file + "|" + platform.rawValue }

    /// Parses `flow_run` text: "PASSED file" or "FAILED file", then "Failing step: ...".
    static func outcome(from r: ToolReply) -> FlowOutcome {
        let lines = r.text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let passed = r.ok && (lines.first?.hasPrefix("PASSED") ?? false)
        let step = lines.first { $0.hasPrefix("Failing step: ") }.map { String($0.dropFirst("Failing step: ".count)) }
            ?? lines.first { $0.hasPrefix("Reason: ") }.map { String($0.dropFirst("Reason: ".count)) }
        let shot = lines.first { $0.hasPrefix("Failure screenshot: ") }.map { String($0.dropFirst("Failure screenshot: ".count)) }
        let detail = passed ? "pass" : (step.map { "fail at \($0)" } ?? (lines.first ?? "fail"))
        return FlowOutcome(passed: passed, detail: detail, failingStep: step ?? (passed ? nil : lines.first),
                           screenshot: shot, when: .now)
    }
}

/// Tab bodies share the panel's width and scroll on their own.
private struct StudioScroll<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView(.vertical) { VStack(alignment: .leading, spacing: 12) { content }.frame(maxWidth: .infinity, alignment: .leading) }
            .scrollIndicators(.never)
    }
}

/// Bundle id (iOS) or package name (Android) for the tools that need an app, remembered per project.
private struct BundleField: View {
    let project: Project
    let platform: DevicePlatform
    let placeholder: String
    @AppStorage private var value: String

    init(project: Project, platform: DevicePlatform, placeholder: String) {
        self.project = project; self.platform = platform; self.placeholder = placeholder
        _value = AppStorage(wrappedValue: "", "devices.bundle.\(project.id).\(platform.rawValue)")
    }

    var body: some View {
        TextField(placeholder, text: $value)
            .textFieldStyle(.plain).font(JC.mono(JC.Size.label))
            .padding(.horizontal, 10).frame(height: 28)
            .glassSurface(.pill, cornerRadius: JC.Radius.row)
            .accessibilityLabel(platform == .ios ? "iOS bundle id" : "Android package")
    }
}

private func bundleID(_ project: Project, _ platform: DevicePlatform, demo: Bool) -> String {
    let stored = UserDefaults.standard.string(forKey: "devices.bundle.\(project.id).\(platform.rawValue)") ?? ""
    if !stored.isEmpty { return stored }
    if demo { return "com.example.fitness" }
    return StoreFiles.readPlan(root: project.rootPath)?.bundleID ?? ""
}

// MARK: Flows

struct FlowsTab: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let devices: [DeviceLease]
    let studio: DeviceStudioState
    @State private var flows: [String] = []

    private static let demoFlows = [".maestro/rest-timer.yaml", ".maestro/onboarding.yaml", ".maestro/paywall.yaml"]

    var body: some View {
        StudioScroll {
            HStack {
                SectionLabel("Flows · .maestro")
                Spacer()
            }
            if let help = studio.maestroHelp { maestroCard(help) }
            if flows.isEmpty {
                Text("No flows yet. Ask an agent to write one with flow_write, or add YAML files to .maestro in the project.")
                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            }
            ForEach(flows, id: \.self) { flowRow($0) }
            if let sel = studio.selectedFailure, let (file, platform, o) = failure(for: sel) { failureCard(file, platform, o) }
        }
        .task(id: project.id) {
            if model.isDemo {
                flows = Self.demoFlows
                if studio.flowResults.isEmpty { seedDemo() }
            } else {
                let root = project.rootPath
                flows = await Task.detached { StoreFiles.flows(root: root) }.value
            }
        }
    }

    private func failure(for key: String) -> (String, DevicePlatform, DeviceStudioState.FlowOutcome)? {
        let parts = key.split(separator: "|").map(String.init)
        guard parts.count == 2, let p = DevicePlatform(rawValue: parts[1]), let o = studio.flowResults[parts[0]]?[p] else { return nil }
        return (parts[0], p, o)
    }

    private func flowRow(_ file: String) -> some View {
        let results = studio.flowResults[file] ?? [:]
        let anyFail = results.values.contains { !$0.passed }
        let busy = studio.running.contains { $0.hasPrefix(file + "|") }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: busy ? "circle.dotted" : results.isEmpty ? "circle" : anyFail ? "xmark" : "checkmark")
                    .font(JC.ui(JC.Size.small, weight: .bold))
                    .foregroundStyle(busy ? JC.blue : results.isEmpty ? JC.secondary : anyFail ? JC.redText : JC.greenText)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text((file as NSString).lastPathComponent).font(JC.ui(JC.Size.bodySmall)).lineLimit(1)
                    Text(subtitle(results, busy: busy)).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if let when = results.values.map(\.when).max() {
                    Text(when.compactAge == "now" ? "now" : when.compactAge + " ago").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                }
            }
            HStack(spacing: 6) {
                StudioButton(title: "Run on iOS") { run(file, [.ios]) }.disabled(busy)
                StudioButton(title: "Run on Android") { run(file, [.android]) }.disabled(busy)
                StudioButton(title: "Both") { run(file, [.ios, .android]) }.disabled(busy)
            }
        }
        .padding(10)
        .glassSurface(.card, cornerRadius: JC.Radius.card, tint: anyFail ? JC.red.opacity(0.10) : nil)
    }

    private func subtitle(_ results: [DevicePlatform: DeviceStudioState.FlowOutcome], busy: Bool) -> String {
        if busy { return "Running. Waits for the heavy-job lock, then takes a minute or more." }
        if results.isEmpty { return "Not run in this session" }
        return [DevicePlatform.ios, .android].compactMap { p in
            results[p].map { "\(p == .ios ? "iOS" : "Android") \($0.detail)" }
        }.joined(separator: " · ")
    }

    private func failureCard(_ file: String, _ platform: DevicePlatform, _ o: DeviceStudioState.FlowOutcome) -> some View {
        StudioCard(tint: JC.red.opacity(0.08)) {
            Text("\((file as NSString).lastPathComponent) · \(platform == .ios ? "iOS" : "Android")").font(JC.ui(JC.Size.small, weight: .semibold))
            Text(o.failingStep ?? o.detail).font(JC.mono(JC.Size.label)).foregroundStyle(JC.secondaryStrong).textSelection(.enabled)
            if let shot = o.screenshot, FileManager.default.fileExists(atPath: shot) {
                StudioButton(title: "Show failure screenshot") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: shot)]) }
            }
        }
    }

    private func maestroCard(_ help: String) -> some View {
        StudioCard(tint: JC.amber.opacity(0.08)) {
            Text("Maestro is not installed").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
            Text("Flows run with Maestro (needs Java 17 or newer). Install it in a terminal, then open a new shell so ~/.maestro/bin is on PATH.")
                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong)
            Text(#"curl -Ls "https://get.maestro.mobile.dev" | bash"#).font(JC.mono(JC.Size.label)).textSelection(.enabled)
            HStack {
                StudioButton(title: "Copy command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(#"curl -Ls "https://get.maestro.mobile.dev" | bash"#, forType: .string)
                }
                StudioButton(title: "Dismiss") { studio.maestroHelp = nil }
            }
        }
    }

    private func run(_ file: String, _ platforms: [DevicePlatform]) {
        Task {
            for p in platforms {
                let key = DeviceStudioState.key(file, p)
                studio.running.insert(key)
                defer { studio.running.remove(key) }
                guard let device = devices.first(where: { $0.platform == p }) else {
                    studio.flowResults[file, default: [:]][p] = .init(
                        passed: false, detail: "no \(p == .ios ? "simulator" : "emulator") running", failingStep: nil, screenshot: nil, when: .now)
                    continue
                }
                let r = await model.tools.call("flow_run", ["platform": p.rawValue, "device": device.id, "file": file,
                                                            "project": project.rootPath], timeout: .seconds(1000))
                if r.isMaestroMissing { studio.maestroHelp = r.text; break }
                var o = DeviceStudioState.outcome(from: r)
                if !r.ok && !r.text.hasPrefix("FAILED") { o.detail = r.text; o.failingStep = r.text }
                studio.flowResults[file, default: [:]][p] = o
                if !o.passed { studio.selectedFailure = key }
            }
        }
    }

    private func seedDemo() {
        let f = Self.demoFlows
        studio.flowResults[f[0]] = [
            .ios: .init(passed: true, detail: "pass", failingStep: nil, screenshot: nil, when: .now.addingTimeInterval(-120)),
            .android: .init(passed: false, detail: "fail at step 4", failingStep: "Step 4: assertVisible \"1:30\"", screenshot: nil, when: .now.addingTimeInterval(-120)),
        ]
        studio.flowResults[f[1]] = [
            .ios: .init(passed: true, detail: "pass", failingStep: nil, screenshot: nil, when: .now.addingTimeInterval(-3600)),
            .android: .init(passed: true, detail: "pass", failingStep: nil, screenshot: nil, when: .now.addingTimeInterval(-3600)),
        ]
        studio.flowResults[f[2]] = [
            .ios: .init(passed: true, detail: "pass", failingStep: nil, screenshot: nil, when: .now.addingTimeInterval(-7200)),
            .android: .init(passed: true, detail: "pass", failingStep: nil, screenshot: nil, when: .now.addingTimeInterval(-7200)),
        ]
        studio.selectedFailure = DeviceStudioState.key(f[0], .android)
    }
}

// MARK: Screenshots

struct ScreenshotsTab: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let studio: DeviceStudioState

    var body: some View {
        StudioScroll {
            HStack {
                SectionLabel("Capture plan")
                Spacer()
                StudioButton(title: studio.capturing ? "Capturing" : "Capture all") { captureAll() }
                    .disabled(studio.capturing || (studio.plan == nil && !model.isDemo))
                    .help(studio.plan == nil ? "Needs .joiner/store/plan.json" : "Runs store_capture for the whole plan")
            }
            planCard
            if let s = studio.captureStatus {
                Text(s).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondaryStrong).textSelection(.enabled)
            }
            if studio.shots.isEmpty && studio.scanned {
                Text("No screenshots yet. They land in .joiner/store/<language>/<device>/ after a capture.")
                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            }
            ForEach(groups, id: \.key) { group in
                SectionLabel("\(group.locale) · \(group.device)")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                    ForEach(group.shots) { ShotThumb(shot: $0, width: 92, height: 170) }
                }
            }
        }
        .task(id: project.id) { await reload() }
    }

    private struct Group { var key: String; var locale: String; var device: String; var shots: [StoreShot] }
    private var groups: [Group] {
        var order: [String] = [], map: [String: Group] = [:]
        for s in studio.shots {
            let k = s.locale + "/" + s.device
            if map[k] == nil { order.append(k); map[k] = Group(key: k, locale: s.locale, device: s.device, shots: []) }
            map[k]?.shots.append(s)
        }
        return order.compactMap { map[$0] }
    }

    @ViewBuilder private var planCard: some View {
        StudioCard {
            if let plan = studio.plan {
                Text(plan.summary).font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                Text("\(plan.shotCount) screenshots · \(plan.devices.joined(separator: ", ")) · \(plan.locales.joined(separator: ", ")) · bundle \(plan.bundleID)")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            } else {
                Text("No capture plan").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                Text("Add .joiner/store/plan.json (the store_capture plan: bundleId, devices, locales, appearances, screens) or ask an agent to write it.")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
        }
    }

    private func reload() async {
        if model.isDemo {
            studio.plan = DemoStore.plan
            studio.shots = DemoStore.shots(locale: "en-US")
            studio.scanned = true
            return
        }
        let root = project.rootPath
        let (plan, shots) = await Task.detached { (StoreFiles.readPlan(root: root), StoreFiles.scan(root: root)) }.value
        studio.plan = plan; studio.shots = shots; studio.scanned = true
    }

    private func captureAll() {
        guard let plan = studio.plan else { studio.captureStatus = "Demo mode: nothing is captured."; return }
        studio.capturing = true
        studio.captureStatus = "Capturing. Each shot takes 10 to 20 seconds; simulators boot one at a time."
        Task {
            let r = await model.tools.call("store_capture", ["plan_json": plan.raw, "project": project.rootPath], timeout: .seconds(3000))
            studio.captureStatus = r.text
            studio.capturing = false
            await reload()
        }
    }
}

// MARK: Logs

struct LogsTab: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let devices: [DeviceLease]
    let studio: DeviceStudioState
    @State private var platform: DevicePlatform = .ios
    @State private var level = "error"

    private var device: DeviceLease? { devices.first { $0.platform == platform } }
    private let levels = ["error", "warning", "info", "debug"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StudioTabs(items: [(DevicePlatform.ios, "iOS"), (.android, "Android")], selection: $platform)
                Picker("Level", selection: $level) { ForEach(levels, id: \.self) { Text($0.capitalized).tag($0) } }
                    .labelsHidden().pickerStyle(.menu).frame(width: 110)
                Spacer()
                StudioButton(title: studio.logsBusy ? "Loading" : "Refresh") { refresh() }.disabled(studio.logsBusy)
            }
            BundleField(project: project, platform: platform, placeholder: platform == .ios ? "iOS bundle id" : "Android package")
            Text("\(device?.name ?? "No \(platform == .ios ? "simulator" : "emulator") running") · \(level) and above")
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
            ScrollView {
                Text(studio.logs.isEmpty ? "Press Refresh to read the latest lines for this app." : studio.logs)
                    .font(JC.mono(JC.Size.caption)).lineSpacing(3)
                    .foregroundStyle(studio.logs.isEmpty ? JC.secondary : JC.secondaryStrong)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .glassSurface(.card, cornerRadius: JC.Radius.card)
        }
        .task { if model.isDemo && studio.logs.isEmpty { platform = .android; refresh() } }
    }

    private func refresh() {
        guard let device else { studio.logs = "Boot a \(platform == .ios ? "simulator" : "emulator") first."; return }
        let bundle = bundleID(project, platform, demo: model.isDemo)
        guard !bundle.isEmpty else { studio.logs = "Enter the app's \(platform == .ios ? "bundle id" : "package name") above."; return }
        studio.logsBusy = true
        Task {
            let r = await model.tools.call("app_logs", ["platform": platform.rawValue, "device": device.id,
                                                         "bundle_or_package": bundle, "level": level], timeout: .seconds(90))
            studio.logs = r.text.isEmpty ? "No lines." : r.text
            studio.logsBusy = false
        }
    }
}

// MARK: Perf

struct PerfTab: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let devices: [DeviceLease]
    let studio: DeviceStudioState
    @State private var platform: DevicePlatform = .ios
    @State private var template = "time"

    private var device: DeviceLease? { devices.first { $0.platform == platform } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StudioTabs(items: [(DevicePlatform.ios, "iOS"), (.android, "Android")], selection: $platform)
                Picker("Template", selection: $template) {
                    Text("CPU").tag("time"); Text("Memory").tag("alloc"); Text("Launch").tag("launch")
                }.labelsHidden().pickerStyle(.menu).frame(width: 100)
                Spacer()
                StudioButton(title: studio.perfBusy ? "Recording" : "Record trace", filled: JC.blue) { record() }.disabled(studio.perfBusy)
                    .help("Records for 10 seconds as a heavy job, then summarizes")
            }
            BundleField(project: project, platform: platform, placeholder: platform == .ios ? "iOS bundle id" : "Android package")
            ScrollView {
                Text(studio.perf.isEmpty ? "Records a 10 second trace of the running app and shows a short summary. The raw trace stays on disk under ~/Library/Application Support/JoinerCode/traces for 3 days." : studio.perf)
                    .font(studio.perf.isEmpty ? JC.ui(JC.Size.small) : JC.mono(JC.Size.caption)).lineSpacing(3)
                    .foregroundStyle(studio.perf.isEmpty ? JC.secondary : JC.secondaryStrong)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .glassSurface(.card, cornerRadius: JC.Radius.card)
        }
    }

    private func record() {
        guard let device else { studio.perf = "Boot a \(platform == .ios ? "simulator" : "emulator") first."; return }
        let bundle = bundleID(project, platform, demo: model.isDemo)
        guard !bundle.isEmpty else { studio.perf = "Enter the app's \(platform == .ios ? "bundle id" : "package name") above."; return }
        studio.perfBusy = true
        studio.perf = "Recording..."
        Task {
            let r = await model.tools.call("perf_trace", ["platform": platform.rawValue, "device": device.id,
                                                           "bundle_or_package": bundle, "template": template, "seconds": 10],
                                           timeout: .seconds(600))
            studio.perf = r.text
            studio.perfBusy = false
        }
    }
}
