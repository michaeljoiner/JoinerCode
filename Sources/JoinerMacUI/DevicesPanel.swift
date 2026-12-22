import SwiftUI
import AppKit
import JoinerProtocol

enum DevicesTab: String, CaseIterable, Sendable {
    case live, flows, screenshots, logs, perf
    var title: String {
        switch self {
        case .live: "Live"
        case .flows: "Flows"
        case .screenshots: "Screenshots"
        case .logs: "Logs"
        case .perf: "Perf"
        }
    }
    var symbol: String {
        switch self {
        case .live: "iphone"
        case .flows: "play.circle"
        case .screenshots: "photo.on.rectangle"
        case .logs: "text.alignleft"
        case .perf: "gauge.with.dots.needle.33percent"
        }
    }
}

/// The panel's five views as one labeled segmented control. `TabsAndTools` moves the tools to a row of
/// their own when the panel is too narrow for both, so the labels never truncate.
struct DeviceTabIcons: View {
    @Binding var selection: DevicesTab
    var body: some View {
        JCSegmented(items: DevicesTab.allCases.map { JCSegment(value: $0, title: $0.title) },
                    selection: selection) { selection = $0 }
            .accessibilityLabel("Devices view")
    }
}

/// A panel header: the first view at the leading edge and the rest at the trailing edge, on one row
/// when their natural widths fit, else each on a row of its own, all from the leading edge. A stacked
/// view is offered the panel's width, so one that can shorten itself does; labels never truncate or run
/// past the panel's edge, and the views keep their identity (and state) when the layout changes.
struct TabsAndTools: Layout {
    var spacing: CGFloat = 8

    static func fitsOnOneRow(_ widths: [CGFloat], spacing: CGFloat, in width: CGFloat?) -> Bool {
        guard let width else { return true }
        return widths.reduce(0, +) + spacing * CGFloat(max(0, widths.count - 1)) <= width + 0.5
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let shown = sizes.filter { $0.width > 0 }
        let natural = shown.map(\.width).reduce(0, +) + spacing * CGFloat(max(0, shown.count - 1))
        guard !Self.fitsOnOneRow(shown.map(\.width), spacing: spacing, in: proposal.width) else {
            return CGSize(width: proposal.width ?? natural, height: sizes.map(\.height).max() ?? 0)
        }
        let rows = stacked(subviews, width: proposal.width).filter { $0.width > 0 }
        return CGSize(width: proposal.width ?? natural,
                      height: rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1)))
    }

    private func stacked(_ subviews: Subviews, width: CGFloat?) -> [CGSize] {
        subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let shown = sizes.filter { $0.width > 0 }
        if Self.fitsOnOneRow(shown.map(\.width), spacing: spacing, in: bounds.width) {
            var x = bounds.maxX
            for (i, v) in subviews.enumerated().reversed() {
                let s = sizes[i]
                if i == 0 {
                    v.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(s))
                } else {
                    v.place(at: CGPoint(x: x, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(s))
                    if s.width > 0 { x -= s.width + spacing }
                }
            }
        } else {
            var y = bounds.minY
            let rows = stacked(subviews, width: bounds.width)
            for (i, v) in subviews.enumerated() {
                let s = rows[i]
                v.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                        proposal: ProposedViewSize(width: bounds.width, height: s.height))
                if s.width > 0 { y += s.height + spacing }
            }
        }
    }
}

/// E2 and the Devices artboard: live frames for every booted simulator or emulator, plus tabs for
/// Maestro flows, store screenshots, app logs and perf traces. Devices come from the lease list; this
/// project's devices come first.
struct DevicesPanel: View {
    @Environment(AppModel.self) private var model
    let project: Project
    private var studio: DeviceStudioState { model.studio(for: project.id) }
    /// Device zoom; 0 is Fit (the phones fill the panel).
    @AppStorage("deviceZoom") private var zoom: Double = 0
    @State private var area: CGSize = .zero

    static let zoomSteps: [Double] = [0.5, 0.67, 0.8, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    /// Name, holder, slim or stock, and controls under each frame.
    static let tileChrome: CGFloat = 104

    /// Frame scale and panel width follow the device count so one phone fills the panel and
    /// three or four still fit without scrolling sideways.
    static func scale(for count: Int) -> CGFloat { count == 1 ? 1.4 : count == 2 ? 1 : 0.78 }
    /// `wide`: a device shows a landscape screen, so tiles get a wide frame, one per row.
    static func idealWidth(for count: Int, tab: DevicesTab = .live, wide: Bool = false) -> CGFloat {
        if tab != .live { return 520 }
        let n = CGFloat(min(max(count, 1), 4))
        let perRow = wide ? 1 : min(n, 2)
        let tile = wide ? DeviceFrame.wideTileWidth : DeviceFrame.tileWidth
        return perRow * tile * scale(for: count) + (perRow - 1) * 16 + 32 + (count > 2 ? 0 : 40)
    }
    static func minWidth(for count: Int, tab: DevicesTab = .live, wide: Bool = false) -> CGFloat {
        tab == .live ? max(260, idealWidth(for: count, wide: wide) - 20) : 420
    }

    private var tab: DevicesTab { model.deviceTabs[project.id] ?? .live }

    var body: some View {
        let all = sortedDevices
        // Flows, logs and traces need a device on this Mac.
        let devices = tab == .live ? all : all.filter { $0.remoteHost == nil }
        VStack(spacing: 12) {
            header(count: devices.count)
            if tab == .flows || tab == .logs || tab == .perf {
                ForEach([DevicePlatform.ios, .android], id: \.self) { platform in
                    let available = devices.filter { $0.platform == platform }
                    if !available.isEmpty || studio.targets[platform] != nil {
                        Picker(platform == .ios ? "iPhone or iPad" : "Android", selection: Binding(
                            get: { studio.targets[platform] ?? available.first?.id ?? "" },
                            set: { studio.targets[platform] = $0 })) {
                            if let id = studio.targets[platform], !available.contains(where: { $0.id == id }) {
                                Text("Disconnected").tag(id)
                            }
                            ForEach(available) { device in Text(device.name).tag(device.id) }
                        }
                        .disabled(studio.busy || studio.logsBusy)
                        .onChange(of: available.map(\.id), initial: true) { _, ids in
                            if studio.targets[platform] == nil, let first = ids.first { studio.targets[platform] = first }
                        }
                    }
                }
            }
            switch tab {
            case .live: liveContent(devices)
            case .flows: FlowsTab(project: project, devices: devices, studio: studio)
            case .screenshots: ScreenshotsTab(project: project, studio: studio)
            case .logs: LogsTab(project: project, devices: devices, studio: studio)
            case .perf: PerfTab(project: project, devices: devices, studio: studio)
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(QI.text.opacity(0.02))
    }

    private func header(count: Int) -> some View {
        let binding = Binding<DevicesTab>(get: { tab }, set: { new in
            withAnimation(.smooth(duration: 0.25)) { model.deviceTabs[project.id] = new }
        })
        let max = model.deviceLimit ?? model.store.policy.maxBootedDevices
        return VStack(alignment: .leading, spacing: 8) {
            // One row when the tabs and the tools fit side by side, else the tools on a row of their own,
            // from the same edge as the tabs.
            TabsAndTools(spacing: 10) {
                DeviceTabIcons(selection: binding)
                // Labels when they fit, icons with tooltips when not, two rows in the narrowest panel.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { deviceTools(count: count, max: max); simTools(titled: true); expandButton }
                    HStack(spacing: 8) { deviceTools(count: count, max: max); simTools(titled: false); expandButton }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) { deviceTools(count: count, max: max) }
                        HStack(spacing: 8) { simTools(titled: false); expandButton }
                    }
                }
            }
            if tab == .live && localDevices.count >= max {
                Text("All \(max) device slots in use. Agents that need another wait for one to shut down.")
                    .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
            }
            if tab == .live { SimSlimHeader() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func deviceTools(count: Int, max: Int) -> some View {
        if tab == .live {
            if localDevices.count < max { AndroidStartMenu(running: localDevices) }
            if count > 0 { zoomControls(count: count) }
            MuteButton()
        }
    }

    @ViewBuilder private func simTools(titled: Bool) -> some View {
        if tab == .live, model.store.system?.simslimInstalled == true { SimToolButtons(project: project, titled: titled) }
    }

    private var expandButton: some View {
        Button { model.expandedDevices.toggle() } label: {
            Image(systemName: model.expandedDevices ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.expandedDevices ? "Show alongside agents" : "Expand devices")
        .accessibilityLabel(model.expandedDevices ? "Show alongside agents" : "Expand devices")
    }

    @ViewBuilder private func liveContent(_ devices: [DeviceLease]) -> some View {
        if devices.isEmpty {
            emptyState
            Spacer(minLength: 0)
        } else {
            let wide = devices.contains { model.wideDevices.contains($0.id) }
            let scale = currentScale(devices, wide: wide)
            ScrollView([.vertical, .horizontal]) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: tileWidth(wide: wide) * scale), spacing: 16)], spacing: 18) {
                    ForEach(devices) { d in
                        DeviceTile(lease: d, scale: scale, project: project)
                    }
                }
                // A set width: adaptive columns need one, and past the panel's width it scrolls sideways.
                // Clear of a vertical scroll bar when the system draws one beside the content.
                .frame(width: max(area.width - Self.scrollBar, tileWidth(wide: wide) * scale + 8))
                .padding(.top, 4)
            }
            // At Fit everything shows; zoomed past it, the scroll bars say there's more to see.
            .scrollIndicators(zoom > 0 ? .automatic : .never)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { area = $0 }
        }
    }

    private func tileWidth(wide: Bool) -> CGFloat { wide ? DeviceFrame.wideTileWidth : DeviceFrame.tileWidth }

    /// The zoom in use: the chosen step, or for Fit the largest that shows every device in the panel.
    /// A chosen step never makes a tile wider than the panel, so nothing runs off its side; past the
    /// panel's height it scrolls.
    private func currentScale(_ devices: [DeviceLease], wide: Bool) -> CGFloat {
        guard zoom > 0 else { return fitScale(devices, wide: wide) }
        return Self.zoomed(zoom, tileWidth: tileWidth(wide: wide), area: area.width)
    }

    /// The width a vertical scroll bar takes from the content: none with overlay scroll bars.
    static var scrollBar: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    static func zoomed(_ zoom: Double, tileWidth: CGFloat, area: CGFloat) -> CGFloat {
        guard area > 40, tileWidth > 0 else { return zoom }
        return min(zoom, ((area - 8 - scrollBar) / tileWidth * 100).rounded(.down) / 100)
    }

    private func fitScale(_ devices: [DeviceLease], wide: Bool) -> CGFloat {
        // The tallest screen decides: a landscape iPad is much taller than a landscape phone.
        let tallest = devices.map { (model.deviceScreens[$0.id] ?? DeviceFrame.screen).height }.max() ?? DeviceFrame.screen.height
        return Self.fitScale(count: devices.count, tile: CGSize(width: tileWidth(wide: wide), height: tallest + 2 * DeviceFrame.inset), area: area)
    }

    /// The largest scale at which `count` tiles of this size (plus their controls) all show in `area`.
    static func fitScale(count: Int, tile: CGSize, area: CGSize) -> CGFloat {
        guard area.width > 40, area.height > 120 else { return Self.scale(for: count) }
        let w = tile.width, h = tile.height
        var best: CGFloat = 0.3
        for cols in 1...max(1, count) {
            let rows = CGFloat((count + cols - 1) / cols)
            let byWidth = (area.width - CGFloat(cols - 1) * 16 - 8) / (CGFloat(cols) * w)
            let byHeight = (area.height - 8 - (rows - 1) * 18 - rows * Self.tileChrome) / (rows * h)
            best = max(best, min(byWidth, byHeight))
        }
        return min(3, (best * 100).rounded(.down) / 100)
    }

    private func zoomControls(count: Int) -> some View {
        let devices = sortedDevices
        let wide = devices.contains { model.wideDevices.contains($0.id) }
        let shown = currentScale(devices, wide: wide)
        return HStack(spacing: 2) {
            zoomButton("minus", help: "Zoom out (\(Int((shown * 100).rounded()))%)") {
                zoom = Self.zoomSteps.last { $0 < Double(shown) - 0.01 } ?? Self.zoomSteps[0]
            }
            Button { withAnimation(.smooth(duration: 0.25)) { zoom = zoom > 0 ? 0 : 1 } } label: {
                Text(zoom > 0 ? "\(Int((shown * 100).rounded()))%" : "Fit")
                    .font(JC.ui(JC.Size.caption, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(zoom > 0 ? Color.primary : JC.blueText)
                    .frame(minWidth: 38).frame(height: 24)
            }
            .buttonStyle(.plain)
            .help(zoom > 0 ? "Fit the devices to the panel" : "Show at 100%")
            zoomButton("plus", help: "Zoom in (\(Int((shown * 100).rounded()))%)") {
                zoom = Self.zoomSteps.first { $0 > Double(shown) + 0.01 } ?? Self.zoomSteps[Self.zoomSteps.count - 1]
            }
        }
        .padding(.horizontal, 3)
        .background(Capsule().fill(JC.Fill.control))
    }

    private func zoomButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button { withAnimation(.smooth(duration: 0.25)) { action() } } label: {
            Image(systemName: symbol).font(JC.ui(JC.Size.footnote, weight: .bold)).frame(width: 22, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var allDevices: [DeviceLease] { model.bootedDevices }
    /// The ones that take a slot and memory here; simulators on other Macs don't.
    private var localDevices: [DeviceLease] { allDevices.filter { $0.remoteHost == nil } }

    /// This project's devices first, then the rest, oldest boot first within each group.
    private var sortedDevices: [DeviceLease] {
        func mine(_ d: DeviceLease) -> Bool {
            d.holderSessionID.flatMap { model.store.session($0) }?.projectID == project.id
        }
        return allDevices.sorted { a, b in
            let ma = mine(a), mb = mine(b)
            return ma != mb ? ma : a.since < b.since
        }
    }

    private var emptyState: some View {
        EmptyStateView(text: "No device running. When an agent boots a simulator or emulator, it shows up here.")
            .padding(.horizontal, 16).padding(.vertical, 80)
    }
}

/// One device: frame, name, the agent holding it, and icon controls.
struct DeviceTile: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    let lease: DeviceLease
    let scale: CGFloat
    let project: Project
    /// Shown in its own window (DeviceWindow) rather than the Devices panel.
    var poppedOut = false
    @State private var driving = false
    @State private var recording = false
    @State private var folds = false
    @State private var folding = false
    @State private var note: String?
    @State private var noteTask: Task<Void, Never>?

    private var holder: Session? { lease.holderSessionID.flatMap { model.store.session($0) } }

    private var windowKey: DeviceWindowKey { DeviceWindowKey(udid: lease.id, projectID: project.id) }

    var body: some View {
        if !poppedOut && model.poppedDevices.contains(lease.id) {
            poppedPlaceholder
        } else {
            tile
                .onAppear { model.deviceView(lease.id, visible: true) }
                .onDisappear { model.deviceView(lease.id, visible: false) }
                .task(id: driving) { await holdWhileDriving() }
                // The agent holding the device did something: a preview parked on a still screen looks again.
                .onChange(of: lease.holderSessionID.flatMap { model.store.live($0).activity }) {
                    (model.previewSource as? LiveDevicePreviewSource)?.wakeIfParked(lease.id)
                }
        }
    }

    /// What the panel shows while the device is in its own window: no frame, so nothing is captured twice.
    private var poppedPlaceholder: some View {
        HStack(spacing: 10) {
            Image(systemName: lease.platform == .ios ? "iphone.gen3" : "candybarphone").font(JC.ui(JC.Size.subheading)).foregroundStyle(JC.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(lease.name).font(JC.ui(JC.Size.label, weight: .semibold)).lineLimit(1)
                Text("In its own window").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
            }
            Spacer(minLength: 4)
            Button("Show") { openWindow(id: DeviceWindowKey.windowID, value: windowKey) }
                .buttonStyle(PillButtonStyle(height: 26, horizontal: 10))
                .help("Bring the device window to the front")
            Button("Bring back") { dismissWindow(id: DeviceWindowKey.windowID, value: windowKey) }
                .buttonStyle(PillButtonStyle(height: 26, horizontal: 10))
                .help("Close the window and show the device here")
        }
        .padding(10)
        .frame(minWidth: DeviceFrame.tileWidth * scale)
        .background(RoundedRectangle(cornerRadius: JC.Radius.card, style: .continuous).fill(JC.Fill.card))
    }

    private var tile: some View {
        VStack(spacing: 8) {
            DeviceFrame(lease: lease, source: model.previewSource, scale: scale, driving: driving,
                        onTap: { x, y in tap(x: x, y: y) }, onHome: { home() }, onTool: remoteTool)
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Text(lease.name).font(JC.ui(JC.Size.label, weight: .semibold)).lineLimit(1)
                    if !poppedOut {
                        Button { openWindow(id: DeviceWindowKey.windowID, value: windowKey) } label: {
                            Image(systemName: "macwindow.on.rectangle").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondaryStrong)
                                .frame(width: 20, height: 18).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Open in its own window")
                        .accessibilityLabel("Open in its own window")
                    }
                }
                statusLine
                if let place = SimModeText.place(lease) {
                    Label(place, systemImage: "desktopcomputer").font(JC.ui(JC.Size.footnote, weight: .medium))
                        .foregroundStyle(JC.secondaryStrong).lineLimit(1).frame(height: 18)
                        .help("This simulator runs on \(lease.remoteHost ?? "another Mac") and uses no memory here")
                } else if lease.platform == .ios { SimModeChip(lease: lease, report: flash) }
            }
            controls
                .task(id: lease.id) { if lease.platform == .ios, lease.remoteHost == nil { folds = await LiveDevicePreviewSource.folds(id: lease.id) } }
            if let note {
                Text(note).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary).lineLimit(2).multilineTextAlignment(.center)
                    .frame(maxWidth: DeviceFrame.tileWidth * scale)
            }
        }
        .frame(minWidth: DeviceFrame.tileWidth * scale)
    }

    @ViewBuilder private var statusLine: some View {
        if driving {
            HStack(spacing: 5) {
                Dot(color: JC.amber, size: 6)
                Text("You are driving, agents wait").font(JC.ui(JC.Size.footnote, weight: .semibold)).foregroundStyle(JC.amberText)
            }
        } else if let holder {
            HStack(spacing: 5) {
                Dot(color: holder.state.color, size: 6)
                Text(holderText(holder)).font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary).lineLimit(1)
            }
        }
    }

    /// "Take control" and a "..." menu with everything else. A recording in progress keeps its stop
    /// button in view.
    private var controls: some View {
        HStack(spacing: 2) {
            Button { driving.toggle() } label: {
                Text(driving ? "Release" : "Take control").font(JC.ui(JC.Size.label, weight: .medium)).lineLimit(1).fixedSize().padding(.horizontal, 9)
            }
            .buttonStyle(QuietButtonStyle(active: driving))
            .help(driving ? "Give control back. The agent is told what changed on screen" : "Take control: click, drag, scroll and type on the device. Agents can look but not touch until you release it")
            if recording {
                iconButton(.record, enabled: true, help: "Stop recording", tint: JC.red) { toggleRecording() }
            }
            if lease.platform == .android {
                AndroidTileControls(lease: lease, flash: flash, nudge: nudgePreview) { sharedMenuItems }
            } else {
                Menu { sharedMenuItems } label: {
                    Image(systemName: "ellipsis").font(JC.ui(JC.Size.bodySmall)).frame(width: 28, height: 28)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(QuietButtonStyle())
                .fixedSize()
                .help(lease.remoteHost == nil ? "Home, rotate, screenshot and record" : "Home, screenshot and shut down")
                .accessibilityLabel("More")
            }
        }
    }

    /// The device actions every platform has, for the tile's "..." menu.
    @ViewBuilder private var sharedMenuItems: some View {
        if lease.remoteHost != nil { remoteMenuItems } else { localMenuItems }
    }

    /// What works on a simulator on another Mac.
    @ViewBuilder private var remoteMenuItems: some View {
        Button("Home") { home() }
        Button("Save a screenshot") { screenshot() }
        Divider()
        Button("Shut down") {
            flash("Shutting down...")
            Task {
                let r = await model.tools.call("sim_shutdown", deviceArgs, timeout: .seconds(60))
                if !r.ok { flash(r.text) }
            }
        }
    }

    @ViewBuilder private var localMenuItems: some View {
        Button("Home") { home() }
        Button("Rotate") { rotate() }
        if folds {
            let folded = SimFoldControl.folded(hingeAngle: lease.hingeAngle)
            Button(SimFoldControl.help(folded: folded)) { fold(SimFoldControl.request(folded: folded)) }
                .disabled(folding)
        }
        Divider()
        Button("Show flows for this device") {
            let studio = model.studio(for: project.id)
            studio.targets[lease.platform] = lease.id
            model.openProject(project.id)
            model.panels[project.id] = .devices
            model.deviceTabs[project.id] = .flows
        }.disabled(model.studio(for: project.id).busy)
        Button("Save a screenshot") { screenshot() }
        Button(recording ? "Stop recording" : (lease.platform == .android ? "Record (up to 3 minutes)" : "Record")) { toggleRecording() }
    }

    private func iconButton(_ a: DeviceAction, enabled: Bool, help: String, tint: Color? = nil, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: a == .record && recording ? "stop.circle.fill" : a.symbol).font(JC.ui(JC.Size.bodySmall))
                .frame(width: 28, height: 28)
        }
        .buttonStyle(QuietButtonStyle(tint: tint))
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(a.title)
    }

    /// The agent's tab title, plus its project when that isn't the one on screen.
    private func holderText(_ s: Session) -> String {
        guard s.projectID != project.id, let p = model.store.project(s.projectID) else { return "\(model.displayTitle(s)) · \(s.state.label)" }
        return "\(model.displayTitle(s)) · \(p.name)"
    }

    private func flash(_ text: String) {
        note = text
        noteTask?.cancel()
        noteTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { note = nil }
        }
    }

    /// Agents can't touch the device while the user drives it (`device_hold`). The hold ends with the driving,
    /// or with this view; it is renewed because the daemon drops one after 30 minutes (this app may have quit).
    private func holdWhileDriving() async {
        guard driving else { return }
        let tools = model.tools, id = lease.id
        while !Task.isCancelled {
            let r = await tools.call("device_hold", ["device": id, "held": true], timeout: .seconds(30))
            if !r.ok { flash("Agents can still use this device: \(r.text)") }
            try? await Task.sleep(for: .seconds(20 * 60))
        }
        // Its own task: this one is cancelled, and the release must still go out.
        Task { _ = await tools.call("device_hold", ["device": id, "held": false], timeout: .seconds(30)) }
    }

    /// Runs one input tool for a simulator on another Mac.
    private func remoteTool(_ name: String, _ args: [String: any Sendable]) async {
        let r = await model.tools.call(name, args, timeout: .seconds(45))
        if !r.ok { flash(r.text) }
    }

    private var deviceArgs: [String: any Sendable] { lease.platform == .ios ? ["udid": lease.id] : ["serial": lease.id] }

    private func tap(x: Double, y: Double) {
        var args: [String: any Sendable] = ["device": lease.id, "platform": lease.platform == .ios ? "ios" : "android"]
        if lease.platform == .ios { args["x"] = x; args["y"] = y } else { args["x"] = Int(x.rounded()); args["y"] = Int(y.rounded()) }
        Task {
            let r = await model.tools.call("ui_tap", args, timeout: .seconds(30))
            if !r.ok { flash(r.text) }
            nudgePreview()
        }
    }

    private func rotate() {
        let name = lease.platform == .ios ? "sim_rotate" : "emu_rotate"
        Task {
            let r = await model.tools.call(name, deviceArgs.merging(["direction": "right"]) { $1 }, timeout: .seconds(45))
            if !r.ok { flash(r.text) }
            nudgePreview()
        }
    }

    private func home() {
        guard lease.platform == .ios else { press(key: "home"); return }
        Task {
            let r = await model.tools.call("sim_home", deviceArgs, timeout: .seconds(30))
            if !r.ok { flash(r.text) }
            nudgePreview()
        }
    }

    /// Asks the live view for a fresh frame now, since the screen just changed.
    private func nudgePreview() { (model.previewSource as? LiveDevicePreviewSource)?.nudge(lease.id) }

    private func fold(_ state: String) {
        folding = true
        Task {
            let r = await model.tools.call("sim_fold", deviceArgs.merging(["state": state]) { $1 }, timeout: .seconds(60))
            folding = false
            if !r.ok { flash(r.text) }
            nudgePreview()
        }
    }

    private func press(key: String) {
        // Over the live stream when there is one: no adb process per key.
        if let k = AndroidKey(name: key), let s = AndroidScreenHub.shared.stream(for: lease.id), s.press(k) { return }
        Task {
            let r = await model.tools.call("emu_key", deviceArgs.merging(["key": key]) { $1 }, timeout: .seconds(20))
            if !r.ok { flash(r.text) }
            nudgePreview()
        }
    }

    private func screenshot() {
        let dir = project.rootPath + "/.joiner/screenshots"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let stamp = UUID().uuidString
        let device = lease.name.replacingOccurrences(of: "/", with: "-")
        let path = "\(dir)/\(device)--\(stamp).png"
        let name = lease.platform == .ios ? "sim_screenshot" : "emu_screenshot"
        Task {
            let r = await model.tools.call(name, deviceArgs.merging(["savePath": path, "fullSize": true]) { $1 }, timeout: .seconds(30))
            if r.ok { model.studio(for: project.id).captureRevision += 1 }
            flash(r.ok ? "Saved to Screenshots" : r.text)
        }
    }

    private func toggleRecording() {
        let start = !recording
        recording = start
        var args = deviceArgs
        if start {
            args["path"] = NSTemporaryDirectory() + "joiner-\(Int(Date().timeIntervalSince1970)).mp4"
        }
        Task {
            let r: ToolReply
            if lease.platform == .ios {
                r = await model.tools.call(start ? "sim_record_start" : "sim_record_stop", args, timeout: .seconds(60))
            } else {
                r = await model.tools.call("emu_record", args.merging(["action": start ? "start" : "stop"]) { $1 }, timeout: .seconds(150))
            }
            if !r.ok { recording = !start }
            flash(r.ok ? (start ? "Recording" : r.text) : r.text)
        }
    }
}

extension DeviceAction {
    var symbol: String {
        switch self {
        case .home: "house"
        case .rotate: "rotate.right"
        case .screenshot: "camera"
        case .record: "record.circle"
        }
    }
}

struct DeviceFrame: View {
    let lease: DeviceLease
    let source: DevicePreviewSource
    var scale: CGFloat = 1
    var driving = false
    /// Click on the screen while driving, in the device's tap units (points for iOS, pixels for Android).
    var onTap: ((Double, Double) -> Void)?
    /// Home through the tool, for when a simulator can't take buttons directly.
    var onHome: (() -> Void)?
    /// Runs an input tool, for a simulator on another Mac.
    var onTool: RemoteSimInput.Call?
    /// While driving an iOS simulator: touches, keys and buttons straight to it (SimInput.swift).
    @State private var direct: DirectSimInput?
    /// While driving without the direct route: clicks become `ui_tap` calls.
    @State private var toolInput: (any SimInputRoute)?
    @Environment(AppModel.self) private var model
    @State private var image: NSImage?
    /// A simulator shown straight from its framebuffer (see SimFramebuffer); nil uses screenshots.
    @State private var framebuffer: SimFramebuffer?
    /// An Android device's live stream (see AndroidScreenHub); nil uses screenshots.
    @State private var android: AndroidScreenStream?
    @State private var holder = UUID()
    /// The real screen's corners and Dynamic Island or notch; nil until read.
    @State private var shape: DeviceShape?

    static let inset: CGFloat = 7
    static let screen = CGSize(width: 174, height: 380)
    /// Screen width of a landscape frame, and the tile it makes.
    static let wideScreenWidth: CGFloat = 340
    static var tileWidth: CGFloat { screen.width + 2 * inset }
    static var wideTileWidth: CGFloat { wideScreenWidth + 2 * inset }

    /// The screen box for a picture of this size: always the picture's own shape, so nothing is cut off.
    /// Portrait screens fit inside the tall phone box, landscape ones are `wideScreenWidth` across.
    static func screenSize(for image: NSImage?) -> CGSize { screenSize(forPixels: image?.size) }

    static func screenSize(forPixels size: CGSize?) -> CGSize {
        guard let size, size.width > 0, size.height > 0 else { return screen }
        let aspect = size.width / size.height
        if aspect * screen.height < screen.width { return CGSize(width: (screen.height * aspect).rounded(), height: screen.height) }
        if aspect <= 1 { return CGSize(width: screen.width, height: (screen.width / aspect).rounded()) }
        return CGSize(width: wideScreenWidth, height: (wideScreenWidth / aspect).rounded())
    }

    /// Clockwise quarter turns that show the framebuffer upright: from the UI orientation the simulator
    /// reports for the shown screen, else from the orientation JoinerCode set.
    private var turns: Int { SimGeometry.quarterTurns(screen: framebuffer?.activeInfo, fallback: lease.orientation) }

    /// The framebuffer's size as the user sees it: turned upright.
    private var uprightPixels: CGSize? {
        framebuffer?.pixelSize.map { SimGeometry.uprightSize($0, turns: turns) }
    }

    private var inputRoute: SimInputRoute? { direct ?? toolInput }

    var body: some View {
        let ios = lease.platform == .ios
        let base = framebuffer != nil ? Self.screenSize(forPixels: uprightPixels)
            : android != nil ? Self.screenSize(forPixels: android?.shownSize) : Self.screenSize(for: image)
        let pixels = framebuffer != nil ? uprightPixels : android != nil ? android?.shownSize : image?.size
        let screen = CGSize(width: (base.width * scale).rounded(), height: (base.height * scale).rounded())
        let inset = Self.inset * scale
        // Concentric: the frame's corner is the screen's own plus the frame's thickness.
        let corner = (shape ?? DeviceShape()).cornerFraction(for: pixels) * min(screen.width, screen.height)
        let outer = max(corner + inset, inset * 1.5)
        let working = lease.holderSessionID.flatMap { model.store.session($0) }?.state == .working
        ZStack {
            // The shadow sits on this static shape, not on the stack with the live screen above it,
            // so it isn't recomputed for every frame.
            RoundedRectangle(cornerRadius: outer, style: .continuous).fill(Color(hex: "#08080A"))
                .shadow(color: QI.scrim.opacity(0.45), radius: 10 * min(scale, 1.4), y: 6 * min(scale, 1.4))
            if let framebuffer {
                SimSurfaceView(framebuffer: framebuffer, turns: turns, cornerRadius: corner)
                    .frame(width: screen.width, height: screen.height)
            } else if let android {
                AndroidScreenView(stream: android, crop: android.visibleRect, driving: driving, cornerRadius: corner)
                    .frame(width: screen.width, height: screen.height)
            } else if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: screen.width, height: screen.height)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            } else {
                JCSpinner(size: 14)
            }
            if ios, let shape, let pixels, let sensorTurns = sensorTurns(pixels), let d = shape.display(for: pixels) {
                DeviceSensor(sensor: shape.sensor, width: min(screen.width, screen.height), height: max(screen.width, screen.height),
                             points: min(d.pixels.width, d.pixels.height) / max(d.scale, 1), turns: sensorTurns)
            }
            // Driving a simulator: the owner's mouse, scroll wheel and keys go to it.
            if ios && driving, let route = inputRoute {
                SimInputCapture(route: route) { p, clamp in touchPoint(p, clamp: clamp, box: screen) }
                    .frame(width: screen.width, height: screen.height)
            }
        }
        .frame(width: screen.width + 2 * inset, height: screen.height + 2 * inset)
        .overlay(RoundedRectangle(cornerRadius: outer, style: .continuous).strokeBorder(
            LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.14), .white.opacity(0.24)], startPoint: .topLeading, endPoint: .bottomTrailing),
            lineWidth: max(1, 1.5 * min(scale, 1.4))))
        .overlay {
            if driving || (ios && working) {
                RoundedRectangle(cornerRadius: outer + 3, style: .continuous)
                    .strokeBorder((driving ? JC.amber : JC.claude).opacity(0.8), lineWidth: 1.5).padding(-3)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onEnded { v in
            // A live Android stream takes its own touches (AndroidScreenView).
            // A driven simulator takes its input through SimInputCapture.
            guard driving, android == nil, !(ios && inputRoute != nil), let onTap, let p = devicePoint(for: v.location) else { return }
            onTap(p.x, p.y)
        })
        .contextMenu { if ios { simulatorMenu } }
        .animation(.smooth(duration: 0.25), value: screen)
        .task(id: lease.id) { shape = DeviceShape.cached(lease.id); shape = await DeviceShape.load(lease) }
        .task(id: lease.id) { await feed() }
        .task(id: InputKey(driving: driving, attached: framebuffer != nil)) { await prepareInput() }
        .onChange(of: uprightPixels) { if framebuffer != nil { noteWide(uprightPixels) } }
        .onChange(of: lease.orientation) { rereadScreens() }
        .onChange(of: lease.hingeAngle) {
            framebuffer?.pose = lease.hingeAngle.map(FoldPose.init(hingeDegrees:))
            rereadScreens()
        }
        .onChange(of: android?.shownSize) { noteWide(android?.shownSize) }
        .accessibilityLabel("\(lease.name) screen")
    }

    /// Frames for as long as the frame is on screen: the simulator's framebuffer when it can be had,
    /// else screenshots from the preview source.
    private func feed() async {
        if lease.platform == .ios, lease.remoteHost == nil, source is LiveDevicePreviewSource,
           let fb = await SimFramebufferHub.shared.attach(udid: lease.id, holder: holder) {
            fb.pose = lease.hingeAngle.map(FoldPose.init(hingeDegrees:))
            framebuffer = fb
            noteWide(uprightPixels)
            // Hold the connection until the view goes; no work happens while waiting.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            SimFramebufferHub.shared.detach(udid: lease.id, holder: holder)
            return
        }
        // Android: the scrcpy stream when it can be had. It pushes frames only when the screen changes.
        // If it ends (device gone, server quit) the screenshots below take over.
        if lease.platform == .android, source is LiveDevicePreviewSource {
            AndroidScreenHub.shared.wireAppActivity()
            if let stream = await AndroidScreenHub.shared.attach(deviceID: lease.id, holder: holder) {
                android = stream
                noteWide(stream.shownSize)
                await stream.waitUntilEnded()
                AndroidScreenHub.shared.detach(deviceID: lease.id, holder: holder)
                android = nil
            }
        }
        // Cancelled while connecting: starting the screenshot loop now would only stop another view's.
        if Task.isCancelled { return }
        show(source.currentFrame(for: lease))
        for await frame in source.frames(for: lease) { show(frame) }
    }

    private func show(_ frame: NSImage?) {
        image = frame
        noteWide(frame?.size)
    }

    private func noteWide(_ size: CGSize?) {
        guard let size else { return }
        let box = Self.screenSize(forPixels: size)
        if model.deviceScreens[lease.id] != box { model.deviceScreens[lease.id] = box }
        let wide = size.width > size.height
        if wide != model.wideDevices.contains(lease.id) {
            if wide { model.wideDevices.insert(lease.id) } else { model.wideDevices.remove(lease.id) }
        }
    }

    /// How far the island or notch is turned from the top, or nil to leave it off: a picture turned in an
    /// unknown direction, or a folding phone's squarer screen, where it isn't in the middle.
    private func sensorTurns(_ pixels: CGSize) -> Int? {
        guard min(pixels.width, pixels.height) / max(pixels.width, pixels.height, 1) < 0.6 else { return nil }
        let t = framebuffer != nil ? turns : SimGeometry.quarterTurns(lease.orientation ?? .portrait)
        return (t % 2 == 1) == (pixels.width > pixels.height) ? t : nil
    }

    /// What the input route depends on: control taken, and whether the framebuffer is attached.
    private struct InputKey: Hashable { var driving: Bool; var attached: Bool }

    /// Picks the input route when the owner takes control of a simulator: the direct one when
    /// SimulatorKit can drive it, else taps through the tool. Dropped on release.
    private func prepareInput() async {
        guard lease.platform == .ios, driving else {
            direct = nil
            (toolInput as? RemoteSimInput)?.cancel()
            toolInput = nil
            return
        }
        if toolInput == nil, lease.remoteHost != nil, let onTool {
            toolInput = RemoteSimInput(id: lease.id, call: onTool)
        } else if toolInput == nil {
            let tap = onTap, home = onHome
            toolInput = ToolTapInput(tap: { p in tap?(p.x, p.y) }, home: home)
        }
        if let fb = framebuffer {
            direct = await SimInputHub.shared.route(for: lease.id, device: fb.device)
        }
    }

    /// A point in the screen box (top-left origin) as a touch: on the framebuffer of the screen shown,
    /// turned back from upright; or for screenshots, in the picture's points.
    private func touchPoint(_ p: CGPoint, clamp: Bool, box: CGSize) -> SimTouchPoint? {
        func unit(_ content: CGSize) -> CGPoint? {
            clamp ? SimGeometry.clampedUnitPoint(p, inBox: box, content: content) : SimGeometry.unitPoint(p, inBox: box, content: content)
        }
        if let fb = framebuffer {
            return fb.touchPoint(p, inBox: box, turns: turns, clamp: clamp)
        }
        guard let space = (source as? LiveDevicePreviewSource)?.tapSpace(for: lease), let u = unit(space) else { return nil }
        return SimTouchPoint(surfaceUnit: u, target: 0x32, points: CGPoint(x: u.x * space.width, y: u.y * space.height))
    }

    /// The simulator's screens may have turned (a rotation or fold JoinerCode just made): read their
    /// properties again now and once the animation has settled.
    private func rereadScreens() {
        guard let fb = framebuffer else { return }
        fb.refreshInfo()
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            fb.refreshInfo()
        }
    }

    /// Right-click menu: which screen of a folding phone to show, and hardware buttons while driving.
    @ViewBuilder private var simulatorMenu: some View {
        if let fb = framebuffer, fb.folds {
            Section("Screen") {
                Toggle("Follow the screen in use", isOn: Binding(get: { fb.manual == nil }, set: { if $0 { fb.select(nil) } }))
                ForEach(fb.screens.indices, id: \.self) { i in
                    Toggle(Self.screenTitle(i, of: fb.screens.count), isOn: Binding(get: { fb.manual == i }, set: { if $0 { fb.select(i) } }))
                }
            }
        }
        if lease.simMode != nil, lease.remoteHost == nil { SimModeMenuItems(lease: lease) }
        Section(driving ? "Buttons" : "Buttons (take control first)") {
            ForEach(SimButton.allCases, id: \.self) { b in
                Button(b.title) { press(b) }
                    .disabled(!driving || !canPress(b))
            }
        }
    }

    static func screenTitle(_ i: Int, of count: Int) -> String {
        count == 2 ? (i == 0 ? "Outer screen" : "Inner screen") : "Screen \(i + 1)"
    }

    private func canPress(_ b: SimButton) -> Bool {
        direct != nil || b == .home || (toolInput is RemoteSimInput && [.lock, .shake].contains(b))
    }

    private func press(_ b: SimButton) {
        guard driving else { return }
        if let route = direct ?? toolInput, route.press(b) { return }
        if b == .home { onHome?() }
    }

    /// Maps a point in the frame to device units, allowing for the aspect-fill crop.
    private func devicePoint(for p: CGPoint) -> CGPoint? {
        let space: CGSize?
        if let px = uprightPixels {
            space = LiveDevicePreviewSource.tapSpace(pixels: px, device: lease, scale: framebuffer?.activeInfo?.scale)
        } else {
            space = (source as? LiveDevicePreviewSource)?.tapSpace(for: lease)
        }
        guard let space, space.width > 0 else { return nil }
        let base = framebuffer != nil ? Self.screenSize(forPixels: uprightPixels) : Self.screenSize(for: image)
        return Self.map(p, inset: Self.inset * scale, screen: CGSize(width: (base.width * scale).rounded(), height: (base.height * scale).rounded()),
                        device: space)
    }

    static func map(_ p: CGPoint, inset: CGFloat, screen: CGSize, device: CGSize) -> CGPoint? {
        let local = CGPoint(x: p.x - inset, y: p.y - inset)
        guard local.x >= 0, local.y >= 0, local.x <= screen.width, local.y <= screen.height else { return nil }
        let s = max(screen.width / device.width, screen.height / device.height)
        let ox = (screen.width - device.width * s) / 2, oy = (screen.height - device.height * s) / 2
        let x = (local.x - ox) / s, y = (local.y - oy) / s
        guard x >= 0, y >= 0, x <= device.width, y <= device.height else { return nil }
        return CGPoint(x: x, y: y)
    }
}
