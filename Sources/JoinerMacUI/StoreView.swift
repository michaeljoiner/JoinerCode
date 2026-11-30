import SwiftUI
import AppKit
import JoinerProtocol

/// One row of the listing checks list, parsed from `listing_lint` text.
struct ListingCheck: Identifiable, Equatable {
    enum Level: String { case ok, info, warning, error }
    var id: String
    var level: Level
    var text: String
    var fix: String?

    /// Lines look like `warning [subtitle/repeats]: message Fix: hint`, plus `Keywords: ...` and `Publishable: ...`.
    static func parse(_ text: String) -> (checks: [ListingCheck], publishable: Bool?) {
        var out: [ListingCheck] = []
        var publishable: Bool?
        for (i, raw) in text.split(separator: "\n").enumerated() {
            let line = String(raw)
            if line.hasPrefix("Publishable: ") { publishable = line.contains("yes"); continue }
            if line.hasPrefix("Keywords: ") {
                out.append(ListingCheck(id: "kw\(i)", level: line.contains("wasted terms") ? .warning : .ok, text: line, fix: nil)); continue
            }
            if line == "No issues." { out.append(ListingCheck(id: "ok\(i)", level: .ok, text: "No listing issues", fix: nil)); continue }
            guard let open = line.firstIndex(of: "["), let close = line.firstIndex(of: "]"), open < close,
                  let level = Level(rawValue: line[..<open].trimmingCharacters(in: .whitespaces)) else { continue }
            var message = line[line.index(after: close)...].drop { $0 == ":" || $0 == " " }.description
            var fix: String?
            if let r = message.range(of: " Fix: ") { fix = String(message[r.upperBound...]); message = String(message[..<r.lowerBound]) }
            out.append(ListingCheck(id: "\(i)", level: level, text: message, fix: fix))
        }
        return (out.sorted { $0.level.order > $1.level.order }, publishable)
    }
}

private extension ListingCheck.Level {
    var order: Int { switch self { case .error: 3; case .warning: 2; case .info: 1; case .ok: 0 } }
    var color: Color { switch self { case .error: JC.redText; case .warning: JC.amberText; case .info: JC.blueText; case .ok: JC.greenText } }
    var word: String { switch self { case .error: "error"; case .warning: "fix"; case .info: "note"; case .ok: "good" } }
}

/// ProjectPage.store: the screenshot matrix, App Preview, listing preview and listing checks.
struct StoreView: View {
    @Environment(AppModel.self) private var model
    let project: Project

    @State private var plan: StorePlanInfo?
    @State private var shots: [StoreShot] = []
    @State private var listing: [String: [String: String]] = [:]
    @State private var previews: [(name: String, bytes: Int64)] = []
    @State private var locale = "en-US"
    @State private var checks: [ListingCheck] = []
    @State private var publishable: Bool?
    @State private var linting = false
    @State private var capturing = false
    @State private var importing = false
    @State private var status: String?
    @State private var loaded = false
    @State private var showEditor = false
    @State private var previewRequest: ListingPreviewRequest?
    @State private var uploadTarget: StoreTarget?
    @State private var showTestFlight = false

    private var locales: [String] {
        var seen: [String] = []
        for l in (plan?.locales ?? []) + shots.map(\.locale) + listing.keys.sorted() where !seen.contains(l) { seen.append(l) }
        return seen
    }
    private var visibleShots: [StoreShot] { shots.filter { $0.locale == locale } }
    private func issues(in loc: String) -> Int {
        shots.filter { $0.locale == loc && ($0.caption?.count ?? 0) > StoreFiles.captionLimit }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(spacing: 0) {
                ScrollView { matrix.padding(22).frame(maxWidth: .infinity, alignment: .leading) }.scrollIndicators(.never)
                ScrollView { aside.padding(16) }.scrollIndicators(.never)
                    .resizablePane("storeAside", ideal: 320, range: 260...620)
            }
        }
        .task(id: project.id) { await load() }
        .onAppear { adoptToolRequest() }
        .onChange(of: model.listingPreviewRequest) { _, _ in adoptToolRequest() }
        .sheet(item: $previewRequest) { r in
            ListingPreviewSheet(project: project, request: r, shots: shots, listing: listing)
        }
        .sheet(isPresented: $showEditor) {
            ListingEditorSheet(project: project, locale: locale, initial: listing[locale] ?? [:],
                               captions: shots.filter { $0.locale == locale }.compactMap(\.caption)) { Task { await load() } }
        }
        .sheet(item: $uploadTarget) { t in StoreUploadSheet(project: project, target: t) { Task { await load() } } }
        .sheet(isPresented: $showTestFlight) { TestFlightSheet(project: project) }
    }

    /// A `listing_preview` tool call for this project opens the sheet.
    private func adoptToolRequest() {
        guard let r = model.listingPreviewRequest, r.projectID == project.id else { return }
        model.listingPreviewRequest = nil
        previewRequest = r
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Text("Store · \(project.name)").pageTitle()
            if let plan { StudioChip(text: "Plan: \(plan.summary)") }
            Spacer()
            if let status { Text(status).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(2).frame(maxWidth: 320, alignment: .trailing) }
            StudioButton(title: importing ? "Importing" : "Import from App Store") { importFromStore() }
                .disabled(importing || model.isDemo)
                .help("Download the live listing text and screenshots through the App Store Connect API")
            StudioButton(title: "TestFlight") { showTestFlight = true }
            if plan == nil && !model.isDemo {
                // Capturing needs a plan only someone who knows the app can write: hand it to an agent.
                StudioButton(title: "Set up capture", filled: JC.blue) { setUpCapture() }
                    .help("Start an agent that writes the capture plan for this app")
            } else {
                StudioButton(title: capturing ? "Capturing" : "Capture all", filled: JC.blue) { captureAll() }
                    .disabled(capturing)
                    .help("Takes every screenshot in the plan")
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    // MARK: Matrix

    private var matrix: some View {
        VStack(alignment: .leading, spacing: 18) {
            if visibleShots.isEmpty && loaded {
                StudioCard {
                    if plan == nil && !model.isDemo {
                        Text("No capture plan yet").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                        Text("Import from App Store downloads the screenshots and text that are live now. To make new ones, a plan lists the devices, languages and screens to shoot and how to reach each screen: Set up capture starts an agent that writes it, then Capture all takes the screenshots.")
                            .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("No screenshots for \(locale) yet").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                        Text("Capture all writes them to .joiner/store/\(locale)/<device>/.")
                            .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    }
                }
            }
            ForEach(deviceGroups, id: \.device) { g in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        SectionLabel(g.device)
                        Text("status bar 9:41 · \(g.shots.count) shots").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    }
                    ScrollView(.horizontal) {
                        HStack(spacing: 12) { ForEach(g.shots) { shotCell($0) } }.padding(.bottom, 4)
                    }
                    .scrollIndicators(.never)
                }
            }
            languages
            previewCard
            HStack(spacing: 10) {
                Text("Uploads check sizes, counts and listing text first, and stop on errors.")
                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                Spacer(minLength: 0)
                StudioButton(title: "Upload to App Store Connect") { uploadTarget = .appStore }.help("Pre-flight, then send text and screenshots")
                StudioButton(title: "Upload to Play") { uploadTarget = .play }.help("Needs a Google Play service account in Settings")
            }
        }
    }

    private struct DeviceGroup { var device: String; var shots: [StoreShot] }
    private var deviceGroups: [DeviceGroup] {
        var order: [String] = [], map: [String: [StoreShot]] = [:]
        for s in visibleShots { if map[s.device] == nil { order.append(s.device) }; map[s.device, default: []].append(s) }
        return order.map { DeviceGroup(device: $0, shots: map[$0] ?? []) }
    }

    private func shotCell(_ s: StoreShot) -> some View {
        let long = (s.caption?.count ?? 0) > StoreFiles.captionLimit
        return VStack(spacing: 6) {
            ShotThumb(shot: s)
                .overlay(alignment: .topTrailing) {
                    if long { StudioChip(text: "caption long", tint: JC.amber).padding(6) }
                }
            if let c = s.caption {
                Text(c).font(JC.ui(JC.Size.footnote)).foregroundStyle(long ? JC.amberText : JC.secondary).lineLimit(2)
                    .multilineTextAlignment(.center).frame(width: 108)
            }
        }
        .help(long ? "The caption is over \(StoreFiles.captionLimit) characters and may not fit when framed." : s.name)
    }

    private var languages: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Languages")
            HStack(spacing: 6) {
                ForEach(locales, id: \.self) { l in
                    let n = issues(in: l)
                    Button { locale = l; Task { await lint() } } label: {
                        Text(l + (n > 0 ? " · \(n) issue\(n == 1 ? "" : "s")" : " ✓"))
                    }
                    .buttonStyle(PillButtonStyle(selected: l == locale, tint: n > 0 ? JC.amber : JC.blue, height: 28, horizontal: 11))
                }
            }
        }
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("App Preview video")
            StudioCard {
                if let p = previews.first {
                    HStack(spacing: 12) {
                        Image(systemName: "play.rectangle.fill").font(JC.ui(JC.Size.display)).foregroundStyle(JC.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                            Text(ByteCountFormatter.string(fromByteCount: p.bytes, countStyle: .file) + " · 15 to 30 s, 30 fps H.264, silent audio track")
                                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                        }
                        Spacer()
                        if !model.isDemo {
                            StudioButton(title: "Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: StoreFiles.dir(project.rootPath) + "/previews/" + p.name)])
                            }
                        }
                    }
                } else {
                    Text("No App Preview yet").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
                    Text("Ask an agent to record a flow with sim_record_start and trim it with app_preview_make. The result lands in .joiner/store/previews.")
                        .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                }
            }
        }
    }

    // MARK: Aside

    private var aside: some View {
        let entry = listing[locale] ?? [:]
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionLabel("How it looks in the App Store")
                Spacer()
                StudioButton(title: "Preview") { previewRequest = ListingPreviewRequest(projectID: project.id, locale: locale) }
                StudioButton(title: "Edit listing") { showEditor = true }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProjectTile(name: project.name, colorHex: project.colorHex, size: 44, radius: 11, rootPath: project.rootPath)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry["name"] ?? project.name).font(JC.ui(JC.Size.body, weight: .semibold)).lineLimit(1)
                        Text(entry["subtitle"] ?? "No subtitle").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text("Get").font(JC.ui(JC.Size.small, weight: .bold)).foregroundStyle(JC.blue)
                        .padding(.horizontal, 14).frame(height: 24).background(Capsule().fill(JC.blue.opacity(0.16)))
                }
                HStack(spacing: 6) {
                    ForEach(visibleShots.prefix(3)) { ShotThumb(shot: $0, width: 82, height: 150) }
                }
            }
            .padding(12).glassSurface(.card, cornerRadius: JC.Radius.card)

            HStack {
                SectionLabel(checkTitle)
                Spacer()
                if linting { JCSpinner(size: 14) }
            }
            if listing.isEmpty && loaded {
                Text("No listing text found. Put it in .joiner/store/listing.json (per language: name, subtitle, keywords, description, promotionalText) or ask an agent to.")
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            }
            ForEach(checks) { c in
                HStack(alignment: .top, spacing: 8) {
                    Text(c.text).font(JC.ui(JC.Size.bodySmall)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Text(c.level.word).font(JC.ui(JC.Size.label, weight: .semibold)).foregroundStyle(c.level.color)
                }
                .help(c.fix ?? c.text)
            }
            if !listing.isEmpty {
                HStack {
                    StudioButton(title: "Check again") { Task { await lint() } }.disabled(linting)
                    if problemCount > 0 {
                        StudioButton(title: "Ask an agent to fix the \(problemCount)") { askAgent() }
                            .disabled(targetSession == nil).help(targetSession == nil ? "Start an agent in this project first" : "Sends the issues to the open agent")
                    }
                }
            }
        }
    }

    private var problemCount: Int { checks.filter { $0.level == .error || $0.level == .warning }.count }
    private var checkTitle: String {
        guard !checks.isEmpty else { return "Listing checks" }
        let errors = checks.filter { $0.level == .error }.count
        return "Listing checks · \(errors) error\(errors == 1 ? "" : "s"), \(problemCount - errors) warning\(problemCount - errors == 1 ? "" : "s")"
            + (publishable.map { $0 ? " · publishable" : " · not publishable" } ?? "")
    }

    private var targetSession: Session? {
        let list = model.store.sessions(in: project.id).filter { $0.state != .exited }
        return model.selectedSession[project.id].flatMap { id in list.first { $0.id == id } } ?? list.last
    }

    // MARK: Work

    private func load() async {
        if model.isDemo {
            plan = DemoStore.plan; shots = DemoStore.shots(locale: "en-US") + DemoStore.shots(locale: "de-DE")
            listing = DemoStore.listing; previews = [("rest-timer-24s.mp4", 4_800_000)]
            locale = "en-US"; loaded = true
            await lint(); return
        }
        let root = project.rootPath
        let r = await Task.detached { (StoreFiles.readPlan(root: root), StoreFiles.scan(root: root),
                                       StoreFiles.readListing(root: root), StoreFiles.previews(root: root)) }.value
        plan = r.0; shots = r.1; listing = r.2; previews = r.3
        if !locales.contains(locale), let first = locales.first { locale = first }
        loaded = true
        await lint()
    }

    private func lint() async {
        guard let entry = listing[locale] else { checks = []; return }
        linting = true
        defer { linting = false }
        var args: [String: any Sendable] = ["locale": locale]
        for k in ["name", "subtitle", "keywords", "description", "promotionalText"] { args[k] = entry[k] ?? "" }
        let r = await model.tools.call("listing_lint", args, timeout: .seconds(45))
        guard r.ok else { checks = [ListingCheck(id: "err", level: .error, text: r.text, fix: nil)]; return }
        let parsed = ListingCheck.parse(r.text)
        checks = parsed.checks; publishable = parsed.publishable
    }

    private func captureAll() {
        guard let plan else { status = "Demo mode: nothing is captured."; return }  // only the demo gets here without a plan
        capturing = true
        status = "Capturing. Each shot takes 10 to 20 seconds."
        Task {
            let r = await model.tools.call("store_capture", ["plan_json": plan.raw, "project": project.rootPath], timeout: .seconds(3000))
            status = r.text.split(separator: "\n").first.map(String.init) ?? (r.ok ? "Done" : "Failed")
            capturing = false
            await load()
        }
    }

    /// Pulls the live listing and screenshots into .joiner/store (the store_import tool), then shows them.
    private func importFromStore() {
        importing = true
        status = "Importing from App Store Connect."
        Task {
            let r = await model.tools.call("store_import", ["project": project.rootPath], timeout: .seconds(600))
            status = r.text.split(separator: "\n").first.map(String.init) ?? (r.ok ? "Imported" : "Import failed")
            importing = false
            await load()
        }
    }

    /// Opens the new-agent launcher with the plan-writing task filled in, to review and start.
    private func setUpCapture() {
        model.openLauncher(project: project.id, prompt: """
            Write the App Store screenshot plan for this app at .joiner/store/plan.json (in \(project.rootPath)), \
            so JoinerCode's Store page can capture screenshots with the store_capture tool. Read the store_capture \
            tool description for the plan format. Use the app's real bundle id, the current required iPhone and iPad \
            sizes, en-US plus any languages the app ships, light and dark if the app supports both, and the 5 to 8 \
            screens that best sell the app. For each screen, prefer a deep link the app already handles; otherwise \
            write a short Maestro flow under .maestro/. Check any existing screenshots or store assets in the repo \
            for which screens matter. If an App Store Connect key is set up, first run store_import to pull the \
            live listing and screenshots, and use them to choose the screens. Don't run the capture.
            """)
    }

    private func askAgent() {
        guard let s = targetSession else { return }
        let list = checks.filter { $0.level == .error || $0.level == .warning }
            .map { "- \($0.text)" + ($0.fix.map { " (\($0))" } ?? "") }.joined(separator: "\n")
        model.send(.message(sessionID: s.id, text: "Please fix these App Store listing issues for \(locale) in .joiner/store/listing.json:\n\(list)"))
        status = "Sent to \(s.title)."
    }
}

/// Demo content from the Store artboard.
enum DemoStore {
    static let plan = StorePlanInfo.parse(#"{"bundleId":"com.example.fitness","devices":["iPhone 17 Pro Max","iPad Pro 13-inch (M5)","Pixel 9"],"locales":["en-US","de-DE","ja-JP"],"appearances":["light","dark"],"screens":[{"name":"rest"},{"name":"log"},{"name":"progress"},{"name":"watch"},{"name":"pro"}]}"#)

    static func shots(locale: String) -> [StoreShot] {
        let en = ["Rest that keeps you on pace", "Every set, logged for you", "Progress you can see", "Works on your Watch", "Go Pro for plans"]
        let de = ["Pausen im richtigen Tempo", "Jeder Satz automatisch erfasst", "Fortschritt auf einen Blick", "Funktioniert auf deiner Watch", "Mit Pro bekommst du alle individuellen Trainingspläne"]
        let labels = ["1:30", "Bench 5×5", "+12%", "0:45", "Pro"]
        let tints = ["#2b1d12", "#14263a", "#1c2b1d", "#2a1a33", "#33201a"]
        let caps = locale == "de-DE" ? de : en
        return caps.indices.map { i in
            StoreShot(id: "\(locale)/\(i)", locale: locale, device: "iPhone 6.9\" · 1320 × 2868", name: labels[i], path: nil,
                      caption: caps[i], tint: tints[i])
        }
    }

    static let listing: [String: [String: String]] = [
        "en-US": ["name": "Fitness: Rest Timer & Log", "subtitle": "Lift on pace, every set",
                  "keywords": "workout,rest timer,gym,lifting,log,sets,reps,strength,training,weights,progress",
                  "description": "Track every set and rest on pace.", "promotionalText": "New: Apple Watch rest timer."],
        "de-DE": ["name": "Fitness: Pausen & Log", "subtitle": "Training im Takt",
                  "keywords": "training,pause,timer,gym,kraft", "description": "Jeden Satz erfassen.", "promotionalText": ""],
    ]
}
