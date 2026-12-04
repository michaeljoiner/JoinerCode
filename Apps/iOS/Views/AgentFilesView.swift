import SwiftUI
import JoinerRemoteKit
import JoinerProtocol
import JoinerCore

/// Files an agent made or changed (pages, reports, pictures, documents), newest first. Each opens in
/// the preview, fetched from the computer.
struct AgentFilesView: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    let sessionID: SessionID
    @State private var files: [AgentFile]?
    @State private var problem: String?
    @State private var open: FileChips.PreviewTarget?

    var body: some View {
        NavigationStack {
            Group {
                if let files, !files.isEmpty {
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
