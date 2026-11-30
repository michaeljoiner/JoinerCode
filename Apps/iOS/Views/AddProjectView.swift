import SwiftUI
import JoinerRemoteKit
import JoinerProtocol
import JoinerCore

/// Adds a project from the phone: browse the computer's folders (inside its home folder) and pick one, or
/// make a new folder for a new project. The computer does the work (`listFolders`, `addProject`).
struct AddProjectView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.dismiss) private var dismiss
    /// Called with the added project; nil starts a new agent in it.
    var onAdded: ((Project) -> Void)?
    @State private var stack: [String] = []

    var body: some View {
        NavigationStack(path: $stack) {
            FolderPage(path: nil, add: add)
                .navigationDestination(for: String.self) { FolderPage(path: $0, add: add) }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
        }
        .presentationBackground(JC.bg)
    }

    /// Adds the folder (creating it first when asked). Returns an error to show, or nil.
    private func add(_ path: String, _ create: Bool) async -> String? {
        guard let store = computer?.store else { return "Not connected to your computer." }
        do {
            let project = try await store.request(.addProject(path: path, create: create), as: Project.self, timeout: .seconds(20))
            dismiss()
            if let onAdded { onAdded(project) } else { model.startAgent(in: project.id, on: computer?.id) }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// One folder: add it, make a new folder in it, or go into a subfolder. The first page lists where
/// projects usually live on the computer.
private struct FolderPage: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    let path: String?
    let add: (String, Bool) async -> String?
    @State private var listing: FolderListing?
    @State private var problem: String?
    @State private var working = false
    @State private var naming = false
    @State private var newName = ""

    private var title: String {
        guard let path else { return "Add Project" }
        let name = ComputerPath.lastComponent(path, os: computer?.store.host?.os)
        return listing?.parent == nil && listing != nil ? "Home" : name
    }

    var body: some View {
        List {
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(JC.red).hairlineRow()
            }
            if let listing {
                if path == nil {
                    Section {
                        ForEach(listing.shortcuts) { e in
                            NavigationLink(value: e.path) { FolderRow(entry: e, icon: e.name == "Home" ? "house" : "folder") }
                                .hairlineRow()
                        }
                    } header: { SectionLabel("Start in") }
                } else if let here = listing.path {
                    Section {
                        if let id = existingProject(here) {
                            Label("Already a project: \(computer?.store.project(id)?.name ?? title)", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(JC.text2).hairlineRow()
                        } else if listing.parent != nil {
                            Button { run { await add(here, false) } } label: {
                                Label("Add “\(title)” as a project", systemImage: "plus.circle.fill")
                                    .font(.body.weight(.semibold))
                            }
                            .disabled(working).hairlineRow()
                        }
                        Button { newName = ""; naming = true } label: {
                            Label("New folder here…", systemImage: "folder.badge.plus")
                        }
                        .disabled(working).hairlineRow()
                    }
                    Section {
                        if listing.folders.isEmpty {
                            Text("No folders in here.").foregroundStyle(JC.text2).hairlineRow()
                        }
                        ForEach(listing.folders) { e in
                            NavigationLink(value: e.path) { FolderRow(entry: e, icon: "folder") }
                                .hairlineRow()
                        }
                    } header: { SectionLabel("Folders") }
                }
            } else if problem == nil {
                HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
            }
        }
        .hairlineList()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if working { ProgressView().controlSize(.large) } }
        .task(id: path) { await load() }
        .refreshable { await load() }
        .alert("New project folder", isPresented: $naming) {
            TextField("Name", text: $newName).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Create") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let here = listing?.path, !name.isEmpty else { return }
                run { await add(ComputerPath.appending(name, to: here, os: computer?.store.host?.os), true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Creates the folder on the computer and adds it as a project.")
        }
    }

    private func existingProject(_ path: String) -> ProjectID? {
        computer?.store.projects.first { ComputerPath.same($0.rootPath, path, os: computer?.store.host?.os) }?.id
    }

    private func run(_ work: @escaping () async -> String?) {
        working = true
        problem = nil
        Task {
            problem = await work()
            working = false
        }
    }

    private func load() async {
        guard let store = computer?.store else { problem = "Not connected to your computer."; return }
        do {
            listing = try await store.request(.listFolders(path: path), as: FolderListing.self, timeout: .seconds(15))
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}

private struct FolderRow: View {
    let entry: FolderEntry
    let icon: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.projectID != nil ? "folder.fill" : icon)
                .font(.body).foregroundStyle(entry.projectID != nil ? JC.accent : JC.text2)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).foregroundStyle(JC.text).lineLimit(1)
                if let kind = entry.kind {
                    Text(Self.label(kind)).font(.caption).foregroundStyle(JC.text2)
                }
            }
            Spacer(minLength: 8)
            if entry.projectID != nil {
                Text("Project").font(.caption.weight(.semibold)).foregroundStyle(JC.accent)
            }
        }
        .padding(.vertical, 2)
    }

    static func label(_ k: ProjectKind) -> String {
        switch k {
        case .ios: "Apple app"
        case .android: "Android app"
        case .iosAndAndroid: "iOS and Android"
        case .web: "Web"
        case .mac: "Swift package"
        case .mixed: "App and web"
        case .other: ""
        }
    }
}
