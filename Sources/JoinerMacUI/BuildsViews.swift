import SwiftUI
import AppKit
import JoinerProtocol
import JoinerCore

// The Builds page's sections below this Mac's queue: build computers, remote jobs, project routing, and
// the log panel. They draw from `BuildsModel` values; actions go back through it.

// MARK: Shared bits

/// A section heading in the page's style: label, count, and trailing controls.
struct BuildsSectionHeader<Trailing: View>: View {
    let title: String
    var count: Int?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            SectionLabel(title)
            if let count { Text("\(count)").font(JC.ui(JC.Size.caption, weight: .semibold)).monospacedDigit().foregroundStyle(JC.secondary) }
            Spacer()
            trailing()
        }
        .padding(.horizontal, JC.Space.m)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Lays chips out in rows, wrapping at the width offered.
struct ChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { y += row + spacing; x = 0; row = 0 }
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + row)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            row = max(row, size.height)
        }
    }
}

/// A small chip: "Xcode 27.1", "Copying files".
struct BuildsChip: View {
    let text: String
    var tint: Color?
    var body: some View {
        Text(text).font(JC.ui(JC.Size.footnote, weight: .medium))
            .foregroundStyle(tint.map { $0 } ?? JC.secondaryStrong)
            .lineLimit(1)
            .padding(.horizontal, 7).frame(height: JC.z(18))
            .background(Capsule().fill(tint.map { $0.opacity(0.14) } ?? JC.Fill.selected))
    }
}

/// A job's state as an icon: a spinner while it works, a mark when it ended.
struct RemoteJobIcon: View {
    let phase: RemoteJob.Phase
    var body: some View {
        Group {
            switch phase {
            case .queued: Image(systemName: "hourglass").foregroundStyle(JC.secondary)
            case .syncing, .running, .pulling: JCSpinner(size: 11, color: JC.blue)
            case .succeeded: Image(systemName: "checkmark.circle.fill").foregroundStyle(JC.green)
            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(JC.red)
            case .cancelled: Image(systemName: "minus.circle").foregroundStyle(JC.secondary)
            case .timedOut: Image(systemName: "clock.badge.xmark").foregroundStyle(JC.amber)
            }
        }
        .font(JC.ui(JC.Size.small, weight: .semibold))
        .frame(width: JC.z(16))
        .accessibilityHidden(true)
    }
}

extension RemoteJob.Phase {
    var tint: Color {
        switch self {
        case .queued, .cancelled: JC.secondary
        case .syncing, .running, .pulling: JC.blueText
        case .succeeded: JC.greenText
        case .failed: JC.redText
        case .timedOut: JC.amberText
        }
    }
}

/// How long a job has run: a live clock while it runs (it ticks only while on screen), the total once done.
struct RemoteJobDuration: View {
    let job: RemoteJob
    var size: CGFloat = JC.Size.label

    var body: some View {
        Group {
            if job.phase.isFinished || job.phase == .queued {
                Text(job.phase == .queued ? "waiting" : BuildsFormat.duration(BuildsFormat.seconds(job, now: job.endedAt ?? job.queuedAt)))
            } else {
                Text(job.startedAt ?? job.queuedAt, style: .timer)
            }
        }
        .font(JC.ui(size)).monospacedDigit()
    }
}

// MARK: Availability

/// What the computers section shows when there is nothing to list: not ready, failed, loading, empty.
struct BuildsStateNotice: View {
    let availability: BuildsModel.Availability
    let connected: Bool
    let retry: () -> Void
    let add: () -> Void

    var body: some View {
        switch availability {
        case .notReady:
            JCNotice(icon: "hourglass", tint: JC.blue, title: Text("Remote builds are not available yet"),
                     detail: "This Mac's JoinerCode service doesn't run build computers yet. Builds keep running on this Mac, and computers you add will show here once it does.") {
                Button("Check Again", action: retry).buttonStyle(RectButtonStyle(kind: .quiet, height: 26))
            }
        case .failed(let message):
            JCNotice(icon: "exclamationmark.triangle.fill", tint: JC.red, title: Text("Couldn't load build computers"),
                     detail: message) {
                Button("Try Again", action: retry).buttonStyle(RectButtonStyle(kind: .outline, height: 26))
            }
        case .idle, .loading:
            VStack(alignment: .leading) { SkeletonRows(rows: 2) }
                .padding(JC.cardPadding).frame(maxWidth: .infinity, alignment: .leading).jcCard()
        case .ready:
            if !connected {
                JCNotice(icon: "bolt.horizontal.circle", tint: JC.amber, title: Text("Not connected"),
                         detail: "Build computers show here once JoinerCode's service answers again.") { EmptyView() }
            } else {
                VStack(spacing: JC.Space.m) {
                    Image(systemName: "desktopcomputer.and.arrow.down").font(JC.ui(JC.Size.display)).foregroundStyle(JC.secondary)
                        .accessibilityHidden(true)
                    Text("No build computers yet").font(JC.ui(JC.Size.bodyLarge, weight: .semibold))
                    Text("Add a Mac, Windows PC or Linux computer on your network. Agents can send builds and tests there while this Mac keeps working.")
                        .font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                        .multilineTextAlignment(.center).frame(maxWidth: 380).fixedSize(horizontal: false, vertical: true)
                    Button("Add a Computer…", action: add).settingsPrimaryButton()
                }
                .padding(.vertical, JC.Space.xl).padding(.horizontal, JC.Space.l)
                .frame(maxWidth: .infinity)
                .jcCard()
            }
        }
    }
}

// MARK: Host card

struct BuildHostCardView: View {
    let card: BuildHostCard
    let busy: Bool
    let cancelling: Bool
    let open: (String) -> Void
    let edit: () -> Void
    let check: () -> Void
    let setEnabled: (Bool) -> Void
    let cancel: (String) -> Void
    let clean: () -> Void
    let remove: () -> Void

    @State private var confirmClean = false
    @State private var confirmRemove = false
    @State private var confirmCancel = false

    private var statusTint: Color {
        switch card.status {
        case .ready: JC.green
        case .busy: JC.blue
        case .unchecked, .off: JC.idle
        case .blocked: JC.amber
        case .unreachable: JC.red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: JC.Space.m) {
            top
            switch card.status {
            case .unreachable(let why):
                Label { Text(why).lineLimit(3).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "wifi.exclamationmark") }
                    .font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText)
            case .blocked(let reasons):
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(reasons, id: \.self) { Text($0) }
                }
                .font(JC.ui(JC.Size.small)).foregroundStyle(JC.amberText)
            case .unchecked:
                Text("Not checked yet. Check it to see its memory, disk and tools.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
            default: EmptyView()
            }
            if !card.meters.isEmpty { meters }
            if !card.tools.isEmpty || card.power != nil {
                ChipFlow {
                    ForEach(card.tools, id: \.self) { BuildsChip(text: $0) }
                    if let p = card.power { BuildsChip(text: p, tint: p.contains("battery") || p.contains("heat") || p.contains("hot") ? JC.amber : nil) }
                }
            }
            if let job = card.activeJob { activeJob(job) }
            footer
        }
        .padding(JC.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .jcCard(card.status.isUnreachable ? JC.red : nil)
        .opacity(card.status == .off ? 0.7 : 1)
        .contextMenu { menuItems }
        .confirmationDialog("Delete the mirrors on \(card.host.name)?", isPresented: $confirmClean, titleVisibility: .visible) {
            Button("Delete Mirrors", role: .destructive, action: clean)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes the copies of your projects in \(card.host.resolvedRemoteRoot) on \(card.host.name)"
                 + (card.mirrorBytes.map { " (\(BuildsFormat.bytes($0)))" } ?? "")
                 + ". Your projects on this Mac aren't touched. The next build there copies everything again, so it takes longer.")
        }
        .confirmationDialog("Remove \(card.host.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Agents stop sending builds to \(card.host.name). Its mirrors and this Mac's key stay on it until you delete them there.")
        }
        .confirmationDialog("Cancel this build?", isPresented: $confirmCancel, titleVisibility: .visible) {
            if let j = card.activeJob { Button("Cancel Build", role: .destructive) { cancel(j.id) } }
            Button("Keep Running", role: .cancel) {}
        } message: {
            Text("Stops \(card.activeJob?.label ?? "the job") on \(card.host.name). The agent that started it sees it as cancelled.")
        }
    }

    private var top: some View {
        HStack(alignment: .top, spacing: JC.Space.m) {
            Image(systemName: card.os.cardSymbol)
                .font(JC.ui(JC.Size.iconLarge))
                .foregroundStyle(JC.secondaryStrong)
                .frame(width: JC.z(36), height: JC.z(36))
                .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.control))
                .accessibilityLabel(card.os.title)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.host.name).font(JC.ui(JC.Size.bodyLarge, weight: .semibold)).lineLimit(1)
                Text([card.host.address, card.osVersion.map { "\(card.os.title) \($0)" } ?? card.os.title].joined(separator: " · "))
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: JC.Space.s)
            HStack(spacing: 5) {
                if busy { JCSpinner(size: 9) } else { Dot(color: statusTint) }
                Text(busy ? "Checking" : card.statusText).font(JC.ui(JC.Size.label, weight: .medium)).foregroundStyle(JC.secondaryStrong)
            }
            .padding(.top, 2)
            .accessibilityElement(children: .combine)
            Menu { menuItems } label: {
                Image(systemName: "ellipsis").font(JC.ui(JC.Size.small, weight: .semibold)).foregroundStyle(JC.secondaryStrong)
                    .frame(width: JC.z(24), height: JC.z(22))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("More for \(card.host.name)")
            .accessibilityLabel("More for \(card.host.name)")
        }
    }

    @ViewBuilder private var menuItems: some View {
        Button("Edit…", action: edit)
        Button("Check Now", action: check).disabled(card.status == .off)
        Button(card.host.enabled ? "Turn Off" : "Turn On") { setEnabled(!card.host.enabled) }
        Divider()
        Button("Clean Up Mirrors…") { confirmClean = true }.disabled(!card.reachable)
        Button("Remove…", role: .destructive) { confirmRemove = true }
    }

    private var meters: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(card.meters, id: \.label) { m in
                HStack(spacing: JC.Space.s) {
                    Text(m.label).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).frame(width: JC.z(50), alignment: .leading)
                    if let f = m.fraction {
                        SegmentBar(segments: [(f, m.warn ? JC.amber : JC.blue.opacity(0.85))], height: JC.z(5))
                    } else {
                        Spacer(minLength: 0)
                    }
                    Text(m.value).font(JC.ui(JC.Size.label)).monospacedDigit()
                        .foregroundStyle(m.warn ? JC.amberText : JC.secondaryStrong).lineLimit(1)
                        .frame(minWidth: JC.z(78), alignment: .trailing)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(m.label) \(m.value)")
            }
        }
    }

    private func activeJob(_ job: RemoteJob) -> some View {
        HStack(spacing: JC.Space.s) {
            Button { open(job.id) } label: {
                HStack(spacing: JC.Space.s) {
                    RemoteJobIcon(phase: job.phase)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(job.label).font(JC.mono(JC.Size.label)).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 4) {
                            Text(cancelling ? "Cancelling" : BuildsFormat.phase(job.phase))
                            Text("·")
                            RemoteJobDuration(job: job)
                        }
                        .font(JC.ui(JC.Size.label)).foregroundStyle(JC.blueText)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the log")
            .accessibilityLabel("\(job.label), \(BuildsFormat.phase(job.phase)). Open the log")
            Button("Cancel") { confirmCancel = true }
                .buttonStyle(RectButtonStyle(kind: .outline, height: 24))
                .foregroundStyle(JC.redText)
                .disabled(cancelling)
                .accessibilityLabel("Cancel \(job.label)")
        }
        .padding(.horizontal, JC.Space.s).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.inset))
    }

    private var footer: some View {
        HStack(spacing: JC.Space.s) {
            if let b = card.mirrorBytes, b > 0 {
                Text("Mirrors use \(BuildsFormat.bytes(b))").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                Button("Clean Up…") { confirmClean = true }.buttonStyle(RectButtonStyle(kind: .quiet, height: 22))
                    .font(JC.ui(JC.Size.label)).disabled(!card.reachable || busy)
            }
            Spacer(minLength: 0)
            if let at = card.checkedAt {
                Text("Checked \(at.formatted(.relative(presentation: .named)))").font(JC.ui(JC.Size.footnote)).foregroundStyle(JC.secondary)
            }
        }
    }
}

extension BuildHostCard.Status {
    var isUnreachable: Bool { if case .unreachable = self { true } else { false } }
}

// MARK: Job rows

struct RemoteJobRowView: View {
    let row: RemoteJobRow
    let selected: Bool
    let cancelling: Bool
    let open: () -> Void
    let cancel: () -> Void
    let rerun: () -> Void
    @State private var hover = false

    var body: some View {
        let j = row.job
        Button(action: open) {
            HStack(spacing: JC.Space.m) {
                RemoteJobIcon(phase: j.phase)
                VStack(alignment: .leading, spacing: 2) {
                    Text(j.label).font(JC.mono(JC.Size.small)).lineLimit(1).truncationMode(.middle)
                    Text(row.place).font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary).lineLimit(1)
                }
                Spacer(minLength: JC.Space.m)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(cancelling ? "Cancelling" : BuildsFormat.result(j)).font(JC.ui(JC.Size.label, weight: .medium))
                        .foregroundStyle(j.phase.tint).lineLimit(1)
                    HStack(spacing: 4) {
                        RemoteJobDuration(job: j)
                        if let end = j.endedAt { Text("· \(end.formatted(date: .omitted, time: .shortened))") }
                    }
                    .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                }
            }
            .padding(.horizontal, JC.Space.m).padding(.vertical, JC.Space.s)
            .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
                .fill(selected ? JC.Fill.selected : hover ? JC.Fill.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.horizontal, JC.Space.xs)
        .accessibilityLabel("\(j.label), \(row.place), \(BuildsFormat.result(j))")
        .accessibilityHint("Opens the log")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("Open Log", action: open)
            Button("Copy Command") { copyToPasteboard(j.command) }
            if j.phase.isFinished { Button("Run Again", action: rerun) }
            if !j.phase.isFinished { Button("Cancel Build", role: .destructive, action: cancel).disabled(cancelling) }
        }
    }
}

@MainActor func copyToPasteboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

// MARK: Routing

/// "Where builds run" choices for one project, as menu items (the page's routing rows and the project's
/// context menu both use these).
struct BuildRoutingMenuItems: View {
    @Environment(AppModel.self) private var model
    let project: Project
    let hosts: [String]

    var body: some View {
        let current = project.buildRouting ?? .default
        Section("Where builds run") {
            ForEach(BuildRouting.Mode.allCases, id: \.self) { m in
                Button { set(BuildRoutingChoices.with(mode: m, from: project.buildRouting)) } label: {
                    check(BuildRoutingChoices.title(m), current.mode == m)
                }
            }
        }
        if current.mode != .local, !hosts.isEmpty {
            Section("Build computer") {
                Button { set(BuildRoutingChoices.with(host: nil, from: project.buildRouting)) } label: {
                    check("Any free computer", current.host == nil)
                }
                ForEach(hosts, id: \.self) { h in
                    Button { set(BuildRoutingChoices.with(host: h, from: project.buildRouting)) } label: {
                        check(h, current.host == h)
                    }
                }
            }
        }
    }

    @ViewBuilder private func check(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func set(_ r: BuildRouting?) {
        model.send(.setBuildRouting(projectID: project.id, routing: r))
    }
}

/// The project context menu's "Builds" submenu.
struct ProjectBuildRoutingMenu: View {
    @Environment(AppModel.self) private var model
    let project: Project

    var body: some View {
        let hosts = BuildRoutingChoices.hostChoices(model.builds.hosts.isEmpty ? model.store.buildHosts : model.builds.hosts)
        Menu("Builds: \(BuildRoutingChoices.summary(project.buildRouting))") {
            BuildRoutingMenuItems(project: project, hosts: hosts)
        }
    }
}

struct BuildRoutingSection: View {
    let projects: [Project]
    let hosts: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: JC.Space.s) {
            BuildsSectionHeader(title: "Where each project builds") { EmptyView() }
            VStack(alignment: .leading, spacing: 0) {
                if projects.isEmpty {
                    Text("Projects show here once you add one.").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                        .padding(.horizontal, JC.Space.m).padding(.vertical, JC.Space.s)
                }
                ForEach(projects) { p in
                    HStack(spacing: JC.Space.s) {
                        ProjectTile(name: p.name, colorHex: p.colorHex, size: JC.z(20), radius: JC.z(5), rootPath: p.rootPath)
                        Text(p.name).font(JC.ui(JC.Size.bodySmall)).lineLimit(1)
                        Spacer(minLength: JC.Space.m)
                        Menu {
                            BuildRoutingMenuItems(project: p, hosts: hosts)
                        } label: {
                            Text(BuildRoutingChoices.summary(p.buildRouting)).font(JC.ui(JC.Size.small))
                        }
                        .menuStyle(.button).buttonStyle(RectButtonStyle(kind: .outline, height: 24)).fixedSize()
                        .help(BuildRoutingChoices.detail((p.buildRouting ?? .default).mode))
                        .accessibilityLabel("Where \(p.name) builds: \(BuildRoutingChoices.summary(p.buildRouting))")
                    }
                    .padding(.horizontal, JC.Space.m).padding(.vertical, 6)
                }
            }
            .padding(.vertical, JC.Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .jcCard()
        }
    }
}

// MARK: Session strip

/// "Building on mini · 2:14" for a session whose build runs on a build computer. Opens the job's log.
struct RemoteJobStripChip: View {
    @Environment(AppModel.self) private var model
    let session: SessionID

    var body: some View {
        if let job = model.liveRemoteJob(for: session) {
            Button { model.openRemoteJob(job.id) } label: {
                InfoChip(tint: JC.blue, height: JC.z(24)) {
                    Image(systemName: "hammer").font(JC.ui(JC.Size.tiny, weight: .semibold))
                    Text(BuildsFormat.stripText(job))
                    if job.phase != .queued {
                        Text("·")
                        Text(job.startedAt ?? job.queuedAt, style: .timer).monospacedDigit()
                    }
                }
            }
            .buttonStyle(.plain)
            .help("\(job.label) on \(job.host). Click for the log.")
            .accessibilityLabel("\(BuildsFormat.stripText(job)). Open the log")
        }
    }
}
