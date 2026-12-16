import SwiftUI
import JoinerProtocol
import JoinerCore

/// The Builds page below this Mac's queue: build computers, remote jobs and per-project routing. It reads
/// the store's mirror (hosts, probes, jobs) through `BuildsModel`, which also asks the daemon once when the
/// page opens. While the daemon doesn't run build computers yet, it shows one plain notice instead.
struct BuildsSections: View {
    @Environment(AppModel.self) private var model
    @State private var editor: BuildHostEditor?
    @State private var browser = SSHServiceBrowser()

    private var builds: BuildsModel { model.builds }

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            if let problem = builds.problem {
                JCNotice(icon: "exclamationmark.triangle.fill", tint: JC.red, title: Text("That didn't work"), detail: problem) {
                    Button("Dismiss") { builds.problem = nil }.buttonStyle(RectButtonStyle(kind: .quiet, height: 26))
                }
            }
            computers
            if builds.availability == .ready { jobs }
            if builds.availability != .notReady { routing }
        }
        .task { sync(); await builds.appear() }
        .onDisappear { Task { await builds.disappear() } }
        .onChange(of: model.store.buildHosts) { sync() }
        .onChange(of: model.store.remoteJobs) { sync() }
        .onChange(of: model.store.connected) { sync() }
        .sheet(item: $editor) { e in
            BuildHostEditorSheet(editor: e, browser: browser,
                                 saved: { builds.saved($0) },
                                 remove: { name in Task { await builds.remove(name) } },
                                 done: { editor = nil })
        }
    }

    private func sync() {
        builds.update(hosts: model.store.buildHosts, jobs: model.store.remoteJobs, connected: model.store.connected)
    }

    private func openEditor(_ mode: BuildHostEditor.Mode) {
        editor = BuildHostEditor(mode: mode, existingNames: Set(builds.hosts.map(\.host.name)), request: builds.request)
    }

    // MARK: Computers

    private var computers: some View {
        let cards = BuildsData.cards(hosts: builds.hosts, jobs: builds.jobs)
        return VStack(alignment: .leading, spacing: JC.Space.s) {
            BuildsSectionHeader(title: "Build computers", count: builds.availability == .ready ? cards.count : nil) {
                if builds.availability == .ready, !cards.isEmpty {
                    Button("Check all") { Task { await builds.checkAll() } }
                        .buttonStyle(RectButtonStyle(kind: .quiet, height: 24))
                        .disabled(!builds.busyHosts.isEmpty)
                    Button("Add…") { openEditor(.add) }.buttonStyle(RectButtonStyle(kind: .outline, height: 24))
                }
            }
            if builds.availability != .ready || cards.isEmpty {
                BuildsStateNotice(availability: builds.availability, connected: builds.connected,
                                  retry: { Task { await builds.load(refresh: false) } }, add: { openEditor(.add) })
            } else {
                VStack(spacing: JC.Space.m) {
                    ForEach(cards) { card in
                        BuildHostCardView(
                            card: card, busy: builds.busyHosts.contains(card.host.name),
                            cancelling: card.activeJob.map { builds.cancelling.contains($0.id) } ?? false,
                            open: { id in Task { await builds.openLog(id) } },
                            edit: { openEditor(.edit(card.host)) },
                            check: { Task { await builds.checkAll() } },
                            setEnabled: { on in Task { await builds.setEnabled(card.host, on) } },
                            cancel: { id in Task { await builds.cancel(id) } },
                            clean: { Task { await builds.cleanMirrors(card.host.name) } },
                            remove: { Task { await builds.remove(card.host.name) } })
                    }
                }
            }
        }
    }

    // MARK: Jobs

    @ViewBuilder private var jobs: some View {
        let lists = RemoteJobLists.build(
            jobs: builds.jobs, project: { model.store.project($0)?.name },
            agent: { id in model.store.session(id).map { model.displayTitle($0) } })
        // Live ones are at the top of the page, under Running and Waiting.
        if !lists.recent.isEmpty {
            VStack(alignment: .leading, spacing: JC.Space.s) {
                BuildsSectionHeader(title: "Finished on build computers", count: lists.recent.count) { EmptyView() }
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lists.recent.prefix(30)) { row in
                        RemoteJobRowView(row: row, selected: builds.selectedJobID == row.id,
                                         cancelling: builds.cancelling.contains(row.id),
                                         open: { Task { await builds.openLog(row.id) } },
                                         cancel: { Task { await builds.cancel(row.id) } },
                                         rerun: { Task { await builds.rerun(row.job) } })
                    }
                }
                .padding(.vertical, JC.Space.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .jcCard()
            }
        }
    }

    // MARK: Routing

    private var routing: some View {
        BuildRoutingSection(projects: model.store.projects,
                            hosts: BuildRoutingChoices.hostChoices(builds.hosts.isEmpty ? model.store.buildHosts : builds.hosts))
    }
}

/// The open remote job's log, beside the page.
struct BuildsLogColumn: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let builds = model.builds
        if let log = builds.log {
            let lists = RemoteJobLists.build(
                jobs: builds.jobs.filter { $0.id == log.jobID }, project: { model.store.project($0)?.name },
                agent: { id in model.store.session(id).map { model.displayTitle($0) } })
            HStack(spacing: 0) {
                Divider()
                RemoteJobLogPanel(log: log, row: lists.live.first ?? lists.recent.first,
                                  cancelling: builds.cancelling.contains(log.jobID),
                                  close: { Task { await builds.closeLog() } },
                                  cancel: { Task { await builds.cancel(log.jobID) } },
                                  rerun: { if let j = builds.job(log.jobID) { Task { await builds.rerun(j) } } })
                    .frame(width: 460)
            }
        }
    }
}
