import SwiftUI
import JoinerRemoteKit
import JoinerProtocol
import JoinerCore

/// Files an agent made or changed (pages, reports, pictures, documents), newest first. Each opens in
/// the preview, fetched from the computer.
struct AgentFilesView: View {
    let sessionID: SessionID

    var body: some View { AgentFilesBody(sessionID: sessionID).opensLinks(sessionID: sessionID) }
}

private struct AgentFilesBody: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    let sessionID: SessionID
    @State private var files: [AgentFile]?
    @State private var problem: String?
    @State private var open: FileChips.PreviewTarget?
    @State private var links: [AgentLink]?
    @State private var linksProblem: String?
    @Environment(\.agentLinks) private var opener

    /// The computer serves links, so the screen has a Links section above the files.
    private var showsLinks: Bool { opener.available }

    var body: some View {
        NavigationStack {
            Group {
                if showsLinks {
                    combinedList
                } else if let files, !files.isEmpty {
                    List(files) { f in
                        Button { open = FileChips.PreviewTarget(path: f.path) } label: { row(f) }
                            .buttonStyle(.plain)
                            .hairlineRow()
                    }
                    .hairlineList()
                    .refreshable { await load() }
                } else if files != nil {
                    ContentUnavailableView("No files yet", systemImage: "doc",
                                           description: Text("Pages, reports and pictures the agent makes show up here."))
                } else if let problem {
                    ContentUnavailableView {
                        Label("Can't list files", systemImage: "exclamationmark.triangle")
                    } description: { Text(problem) } actions: {
                        Button("Try again") { Task { await load() } }
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(JC.bg)
            .navigationTitle("Files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationBackground(JC.bg)
        .sheet(item: $open) { FilePreviewView(sessionID: sessionID, path: $0.path) }
        .task { await load() }
        .task(id: showsLinks) { if showsLinks { await loadLinks() } }
    }

    /// Links, then files, each with its own loading, empty and error state.
    private var combinedList: some View {
        List {
            Section {
                if let links, !links.isEmpty {
                    ForEach(links) { link in
                        Button { opener.open(link.target) } label: { linkRow(link) }.buttonStyle(.plain).hairlineRow()
                    }
                } else if links != nil {
                    note("No links yet. Pages, folders and addresses the agent shares show up here.")
                } else if let linksProblem {
                    problemRow("Can't list links", linksProblem) { Task { await loadLinks() } }
                } else {
                    ProgressView().frame(maxWidth: .infinity).hairlineRow()
                }
            } header: { Text("Links").font(.footnote.weight(.semibold)).foregroundStyle(JC.text2) }
            Section {
                if let files, !files.isEmpty {
                    ForEach(files) { f in
                        Button { open = FileChips.PreviewTarget(path: f.path) } label: { row(f) }.buttonStyle(.plain).hairlineRow()
                    }
                } else if files != nil {
                    note("No files yet. Pages, reports and pictures the agent makes show up here.")
                } else if let problem {
                    problemRow("Can't list files", problem) { Task { await load() } }
                } else {
                    ProgressView().frame(maxWidth: .infinity).hairlineRow()
                }
            } header: { Text("Files").font(.footnote.weight(.semibold)).foregroundStyle(JC.text2) }
        }
        .hairlineList()
        .refreshable { await load(); await loadLinks() }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(JC.text2).hairlineRow()
    }

    private func problemRow(_ title: String, _ message: String, retry: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.triangle").font(.subheadline.weight(.semibold)).foregroundStyle(JC.text)
            Text(message).font(.footnote).foregroundStyle(JC.text2)
            Button("Try again", action: retry).font(.footnote.weight(.semibold)).foregroundStyle(JC.accent)
        }
        .hairlineRow()
    }

    private func linkRow(_ link: AgentLink) -> some View {
        let t = link.target
        return HStack(spacing: 12) {
            Image(systemName: Self.icon(t)).font(.body).foregroundStyle(JC.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.title(t)).font(.body).foregroundStyle(JC.text).lineLimit(1)
                Text(Self.detail(t)).font(.footnote).foregroundStyle(JC.text2).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(link.at, format: .relative(presentation: .named)).font(.footnote).foregroundStyle(JC.text2)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    static func icon(_ t: LinkTarget) -> String {
        switch t.kind {
        case .web: isShowcase(t) ? "doc.richtext" : "globe"
        case .local: "network"
        case .folder: "folder"
        case .missing: "questionmark.folder"
        case .file: FileChips.icon(t.path ?? "")
        }
    }

    private static func isShowcase(_ t: LinkTarget) -> Bool { t.url?.lowercased().hasPrefix(SavedPage.linkScheme + "://") == true }

    /// The link's own text, else what it points at.
    static func title(_ t: LinkTarget) -> String {
        if let title = t.title, !title.isEmpty { return title }
        switch t.kind {
        case .web where isShowcase(t): return "\(ShowcaseLogic.name) page"
        case .web, .local: return URL(string: t.url ?? "")?.host() ?? t.url ?? "Link"
        default: return ComputerPath.lastComponent(t.path ?? "")
        }
    }

    /// The host for an address, the file name for a path.
    static func detail(_ t: LinkTarget) -> String {
        switch t.kind {
        case .web where isShowcase(t): return ShowcaseLogic.name
        case .web, .local:
            guard let url = URL(string: t.url ?? ""), let host = url.host() else { return t.url ?? "" }
            return url.port.map { "\(host):\($0)" } ?? host
        default: return ComputerPath.lastComponent(t.path ?? "")
        }
    }

    private func loadLinks() async {
        guard let store = computer?.store else { linksProblem = "Not connected to your computer."; return }
        do {
            links = try await store.request(.listLinks(sessionID: sessionID), as: [AgentLink].self, timeout: .seconds(20))
            linksProblem = nil
        } catch {
            if links == nil { linksProblem = error.localizedDescription }
        }
    }

    private func row(_ f: AgentFile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: FileChips.icon(f.path))
                .font(.body).foregroundStyle(JC.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(ComputerPath.lastComponent(f.path)).font(.body).foregroundStyle(JC.text).lineLimit(1)
                Text(ComputerPath.abbreviate(parentFolder(f.path)))
                    .font(.footnote).foregroundStyle(JC.text2).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(f.modified, format: .relative(presentation: .named)).font(.footnote).foregroundStyle(JC.text2)
                Text(f.size.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(JC.text2).monospacedDigit()
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(f.written == true ? "Written by the agent" : "Changed while the agent ran")
    }

    private func parentFolder(_ path: String) -> String {
        let name = ComputerPath.lastComponent(path)
        return path.hasSuffix(name) ? String(path.dropLast(name.count)) : path
    }

    private func load() async {
        guard let store = computer?.store else { problem = "Not connected to your computer."; return }
        do {
            // An older computer can't decode the command and never answers it, so the wait is short.
            files = try await store.request(.listAgentFiles(sessionID: sessionID), as: [AgentFile].self, timeout: .seconds(20))
            problem = nil
        } catch {
            if files == nil {
                problem = (error as? ClientStore.RequestError)?.message == "The daemon did not answer in time."
                    ? "Your computer's JoinerCode may be too old to list files. Update it, then try again."
                    : error.localizedDescription
            }
        }
    }
}
