import SwiftUI
import UIKit
import JoinerProtocol
import JoinerCore
import JoinerRemoteKit

/// What opens a link from this part of the screen: set by `opensLinks(sessionID:)`, read by the terminal,
/// the reader and the folder list. Does nothing where no screen has set it up.
struct AgentLinkOpener {
    /// The computer works out what a tap on the terminal or a link in a reply points at, then it opens.
    var resolve: @MainActor (LinkTap) -> Void = { _ in }
    /// Opens a target already known (a row in a list).
    var open: @MainActor (LinkTarget) -> Void = { _ in }
    /// The computer can resolve and serve links (it lists `DaemonFeature.links`).
    var available = false
    /// A tap is being resolved: a second tap is ignored until it's done.
    var busy = false
}

private struct AgentLinkOpenerKey: EnvironmentKey {
    static let defaultValue = AgentLinkOpener()
}

extension EnvironmentValues {
    var agentLinks: AgentLinkOpener {
        get { self[AgentLinkOpenerKey.self] }
        set { self[AgentLinkOpenerKey.self] = newValue }
    }
}

extension ClientStore {
    /// Links need the computer's `links` feature; the demo has it.
    func supportsLinks(demo: Bool) -> Bool { supports(DaemonFeature.links, evidence: demo) }
}

/// Where a resolved link opens in the app.
enum LinkDestination: Identifiable {
    case page(address: String)
    case file(path: String)
    case folder(path: String)
    case showcase(SavedPage)

    var id: String {
        switch self {
        case .showcase(let p): "showcase|\(p.id)"
        case .page(let a): "page|\(a)"
        case .file(let p): "file|\(p)"
        case .folder(let p): "folder|\(p)"
        }
    }
}

private struct OpensLinks: ViewModifier {
    let sessionID: SessionID
    @Environment(Computer.self) private var computer: Computer?
    @State private var destination: LinkDestination?
    @State private var resolving = false
    @State private var spinner = false
    @State private var problem: LinkProblem?

    struct LinkProblem: Identifiable {
        let id = UUID()
        var title: String
        var message: String
    }

    private var available: Bool { computer?.store.supportsLinks(demo: computer?.isDemo == true) == true }

    func body(content: Content) -> some View {
        content
            .environment(\.agentLinks, AgentLinkOpener(
                resolve: { tap in resolve(tap) },
                open: { target in open(target) },
                available: available,
                busy: resolving))
            // Markdown links in replies: the web and mail open as they always did; anything else, and
            // localhost, goes to the computer to work out.
            .environment(\.openURL, OpenURLAction { url in
                let scheme = url.scheme?.lowercased() ?? ""
                // A saved page opens in the app on any computer, without asking it to resolve the link.
                if scheme == SavedPage.linkScheme { openShowcase(url.absoluteString); return .handled }
                if ["mailto", "tel", "sms"].contains(scheme) { return .systemAction }
                if ["http", "https"].contains(scheme), !LinkedRequest.isLocal(url) { return .systemAction }
                guard available else { return .systemAction }
                resolve(LinkTap(address: url.absoluteString))
                return .handled
            })
            .overlay(alignment: .top) {
                if spinner {
                    ProgressView().padding(10).glassEffect(.regular, in: .circle).padding(.top, 8)
                        .transition(.opacity).accessibilityLabel("Opening the link")
                }
            }
            .sheet(item: $destination) { dest in
                switch dest {
                case .page(let address): LinkedPageView(sessionID: sessionID, address: address)
                case .file(let path): FilePreviewView(sessionID: sessionID, path: path)
                case .folder(let path): LinkedFolderView(sessionID: sessionID, path: path)
                case .showcase(let page): FilePreviewView(page: page)
                }
            }
            .alert(item: $problem) { p in Alert(title: Text(p.title), message: Text(p.message)) }
            // A small spinner only if the computer takes a moment.
            .task(id: resolving) {
                guard resolving else { spinner = false; return }
                try? await Task.sleep(for: .milliseconds(350))
                if !Task.isCancelled { withAnimation { spinner = true } }
            }
    }

    private func resolve(_ tap: LinkTap) {
        guard !resolving, let store = computer?.store else { return }
        resolving = true
        Task {
            defer { resolving = false }
            do {
                let json = try await store.request(.resolveLink(sessionID: sessionID, tap: tap), timeout: .seconds(20))
                // No link there: nothing happens.
                guard let json, json.trimmingCharacters(in: .whitespacesAndNewlines) != "null" else { return }
                let target = try await Task.detached { try JoinerWire.decoder.decode(LinkTarget.self, from: Data(json.utf8)) }.value
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                open(target)
            } catch {
                problem = LinkProblem(title: "Can't open that link", message: error.localizedDescription)
            }
        }
    }

    private func openShowcase(_ link: String) {
        guard let id = SavedPage.id(fromLink: link) else {
            problem = LinkProblem(title: "Can't open that link", message: "That page link isn't one this iPhone can open.")
            return
        }
        openShowcase(id: id)
    }

    private func openShowcase(id: String) {
        guard let computer else { return }
        Task {
            switch await computer.showcasePage(id: id) {
            case .found(let page): destination = .showcase(page)
            case .deleted: problem = LinkProblem(title: LinkRoute.deletedPageMessage, message: "")
            case .failed(let message): problem = LinkProblem(title: "Can't open that page", message: message)
            }
        }
    }

    private func open(_ target: LinkTarget) {
        switch LinkRoute.route(for: target) {
        case .web(let url): UIApplication.shared.open(url, options: [:], completionHandler: nil)
        case .page(let address): destination = .page(address: address)
        case .file(let path): destination = .file(path: path)
        case .folder(let path): destination = .folder(path: path)
        case .showcase(let id): openShowcase(id: id)
        case .missing(let name):
            problem = LinkProblem(title: LinkRoute.missingMessage, message: name)
        case .unsupported(let message):
            problem = LinkProblem(title: "Can't open that link", message: message)
        }
    }
}

extension View {
    /// Lets this screen open what an agent links to, in sheets on top of it.
    func opensLinks(sessionID: SessionID) -> some View { modifier(OpensLinks(sessionID: sessionID)) }
}

/// A folder the agent linked: its entries, each opening the way a link would. Subfolders push.
struct LinkedFolderView: View {
    @Environment(\.dismiss) private var dismiss
    let sessionID: SessionID
    let path: String
    @State private var stack: [String] = []

    var body: some View {
        NavigationStack(path: $stack) {
            LinkedFolderList(sessionID: sessionID, path: path, root: true)
                .navigationDestination(for: String.self) { LinkedFolderList(sessionID: sessionID, path: $0, root: false) }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationBackground(JC.bg)
        .opensLinks(sessionID: sessionID)
    }
}

private struct LinkedFolderList: View {
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.agentLinks) private var links
    let sessionID: SessionID
    let path: String
    let root: Bool
    @State private var folder: LinkedFolder?
    @State private var problem: String?

    var body: some View {
        Group {
            if let folder, !folder.entries.isEmpty {
                List {
                    ForEach(folder.entries) { entry in
                        if entry.isFolder {
                            NavigationLink(value: entry.path) { row(entry) }.hairlineRow()
                        } else {
                            Button { links.open(LinkTarget(kind: .file, path: entry.path, preview: entry.kind)) } label: { row(entry) }
                                .buttonStyle(.plain).hairlineRow()
                        }
                    }
                    if folder.truncated == true {
                        Text("This folder has more than the first entries shown here.")
                            .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
                    }
                }
                .hairlineList()
                .refreshable { await load() }
            } else if folder != nil {
                ContentUnavailableView("Empty folder", systemImage: "folder")
            } else if let problem {
                ContentUnavailableView {
                    Label("Can't open the folder", systemImage: "exclamationmark.triangle")
                } description: { Text(problem) } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JC.bg)
        .navigationTitle(ComputerPath.lastComponent(path))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func row(_ e: LinkedFolder.Entry) -> some View {
        HStack(spacing: 12) {
            Image(systemName: e.isFolder ? "folder" : FileChips.icon(e.path)).font(.body).foregroundStyle(JC.accent).frame(width: 24)
            Text(e.name).font(.body).foregroundStyle(JC.text).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if !e.isFolder {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(e.modified, format: .relative(presentation: .named)).font(.footnote).foregroundStyle(JC.text2)
                    Text(e.size.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(JC.text2).monospacedDigit()
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        guard let store = computer?.store else { problem = "Not connected to your computer."; return }
        do {
            folder = try await store.request(.listLinkedFolder(sessionID: sessionID, path: path), as: LinkedFolder.self, timeout: .seconds(30))
            problem = nil
        } catch {
            if folder == nil { problem = error.localizedDescription }
        }
    }
}
