import SwiftUI
import JoinerProtocol
import JoinerCore

/// A page and the computer that keeps it.
struct ShowcaseEntry: Identifiable {
    let computer: Computer
    let page: SavedPage
    var id: String { computer.id + "/" + page.id }
}

/// The Showcase tab: what agents made for the owner to look at, across every computer, newest first, as
/// pictures of the pages. The computers keep the pages after the agent is gone; the ones seen here also
/// open while a computer is out of reach.
struct ShowcaseView: View {
    @Environment(AppModel.self) private var model
    /// The last list of each computer that hasn't answered yet, from this iPhone.
    @State private var kept: [String: [SavedPage]] = [:]
    @State private var asked = false
    @State private var problems: [String: String] = [:]
    @State private var query = ""
    @State private var type: String?
    @State private var project: String?
    @State private var open: ShowcaseEntry?
    @State private var deleting: ShowcaseEntry?
    @State private var deleteProblem: String?
    /// What was new when the tab was opened: opening it clears the badge, not the marks on the tiles.
    @State private var newSince: [String: Date] = [:]

    var body: some View {
        let all = entries
        let types = ShowcaseLogic.types(in: all.map(\.page))
        let shown = filtered(all, types: types)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: QI.Metric.space4) {
                    ForEach(notes, id: \.self) { Text($0).font(QI.Typo.secondary).foregroundStyle(QI.textMuted) }
                    if types.count >= 2 { chips(types) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 158, maximum: 260), spacing: QI.Metric.space4, alignment: .top)],
                              alignment: .leading, spacing: QI.Metric.space5) {
                        ForEach(shown) { e in
                            Button { open = e } label: {
                                ShowcaseTile(entry: e, isNew: isNew(e), showsComputer: model.computers.count > 1)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { menu(e) }
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.top, QI.Metric.space2)
            }
            .contentMargins(.bottom, QI.Metric.buttonHeight + QI.Metric.space5, for: .scrollContent)
            .background(JC.bg)
            .overlay { if shown.isEmpty { empty(all) } }
            .screenTitle(ShowcaseLogic.name)
            .searchable(text: $query, prompt: "Search pages")
            .toolbar {
                let names = projects(all)
                if names.count > 1 { ToolbarItem(placement: .topBarTrailing) { projectMenu(names) } }
            }
            .refreshable { await load(again: true) }
        }
        .sheet(item: $open) { FilePreviewView(page: $0.page).environment($0.computer) }
        .confirmationDialog("Delete this page?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { e in
            Button("Delete", role: .destructive) { Task { await delete(e) } }
        } message: { e in Text("\"\(e.page.title)\" goes from \(e.computer.name) and this iPhone. The file it was made from stays.") }
        .alert("Couldn't delete the page", isPresented: Binding(get: { deleteProblem != nil }, set: { if !$0 { deleteProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(deleteProblem ?? "") }
        .onAppear {
            newSince = model.showcaseSeen
            model.markShowcaseSeen()
        }
        // Saved while this is on screen: seen.
        .onChange(of: model.computers.map(\.store.latestPageAt)) { if model.selectedTab == .showcase { model.markShowcaseSeen() } }
        .onChange(of: model.computers.map(\.store.pages)) { keepLists() }
        // Again when a computer comes in reach.
        .task(id: model.computers.map(\.isReachable)) { await load(again: false) }
    }

    // MARK: What to show

    private var entries: [ShowcaseEntry] {
        model.computers
            .flatMap { c in (c.store.pages ?? kept[c.id] ?? []).map { ShowcaseEntry(computer: c, page: $0) } }
            .sorted { $0.page.updatedAt > $1.page.updatedAt }
    }

    private func filtered(_ all: [ShowcaseEntry], types: [String]) -> [ShowcaseEntry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let names = projects(all)
        return all.filter { e in
            if let type, types.contains(type), e.page.type != type { return false }
            if let project, names.contains(project), e.page.projectName != project { return false }
            guard !q.isEmpty else { return true }
            return [e.page.title, e.page.summary, e.page.projectName, e.page.agentTitle].contains { $0?.localizedCaseInsensitiveContains(q) == true }
        }
    }

    private func projects(_ all: [ShowcaseEntry]) -> [String] {
        Set(all.compactMap(\.page.projectName)).filter { !$0.isEmpty }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func isNew(_ e: ShowcaseEntry) -> Bool { ShowcaseLogic.hasNew(latest: e.page.updatedAt, seen: newSince[e.computer.id]) }

    /// One line for each computer whose list may be old, and why.
    private var notes: [String] {
        guard asked else { return [] }
        return model.computers.compactMap { c in
            if !c.isReachable { return "\(c.name) is out of reach. Pages you've seen before still open." }
            return problems[c.id].map { "\(c.name): \($0)" }
        }
    }

    @ViewBuilder private func empty(_ all: [ShowcaseEntry]) -> some View {
        if !all.isEmpty {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass", description: Text("Try another search or filter."))
        } else if asked {
            ContentUnavailableView("Nothing here yet", systemImage: "photo.on.rectangle.angled",
                                   description: Text("Ask an agent for a plan, a preview, a report or screenshots. It stays here after the agent is gone."))
        } else {
            ProgressView()
        }
    }

    // MARK: Controls

    private func chips(_ types: [String]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("All", nil, selected: !types.contains(type ?? ""))
                ForEach(types, id: \.self) { chip($0.capitalized, $0, selected: type == $0) }
            }
        }
        .scrollIndicators(.never).scrollClipDisabled()
    }

    private func chip(_ title: String, _ value: String?, selected: Bool) -> some View {
        Button { withAnimation(.snappy) { type = value } } label: {
            Text(title).font(.footnote.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 12).frame(height: 32)
                .background(Capsule().fill(selected ? QI.accent : QI.control))
                .foregroundStyle(selected ? QI.onAccent : QI.text)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) pages")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func projectMenu(_ names: [String]) -> some View {
        Menu {
            Picker("Project", selection: $project) {
                Text("All projects").tag(String?.none)
                ForEach(names, id: \.self) { Text($0).tag(String?.some($0)) }
            }
        } label: {
            Image(systemName: project == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("Project")
        .accessibilityValue(project ?? "All projects")
    }

    @ViewBuilder private func menu(_ e: ShowcaseEntry) -> some View {
        if let id = e.page.sessionID, e.computer.store.session(id) != nil {
            Button { model.openAgent(id, on: e.computer.id) } label: { Label("Open agent", systemImage: "square.stack.3d.up") }
        }
        if e.computer.isReachable {
            Button(role: .destructive) { deleting = e } label: { Label("Delete", systemImage: "trash") }
        }
    }

    // MARK: Loading

    private func load(again: Bool) async {
        for c in model.computers where c.store.pages == nil && kept[c.id] == nil && !c.isDemo {
            let cache = c.pageCache
            kept[c.id] = await Task.detached { cache.list() }.value
        }
        // One slow computer doesn't hold up the others.
        let loads = model.computers.filter(\.isReachable).map { c in Task { await loadPages(of: c, again: again) } }
        await withTaskCancellationHandler {
            for l in loads { await l.value }
        } onCancel: { for l in loads { l.cancel() } }
        if !Task.isCancelled { asked = true }
    }

    private func loadPages(of c: Computer, again: Bool) async {
        // A computer too old to keep pages just has none.
        guard c.store.supports(DaemonFeature.pages, evidence: c.isDemo) else { return }
        do {
            _ = try await c.store.loadPages(again: again)
            problems[c.id] = nil
        } catch {
            if !Task.isCancelled { problems[c.id] = error.localizedDescription }
        }
    }

    /// The copies on this iPhone follow the lists.
    private func keepLists() {
        for c in model.computers where !c.isDemo {
            guard let list = c.store.pages, list != kept[c.id] else { continue }
            kept[c.id] = list
            let cache = c.pageCache
            Task.detached { cache.save(list) }
        }
    }

    private func delete(_ e: ShowcaseEntry) async {
        do {
            _ = try await e.computer.store.request(.removePage(id: e.page.id), timeout: .seconds(20))
            // A computer that sends no page events is told here.
            withAnimation { e.computer.store.apply(.pageRemoved(id: e.page.id)) }
        } catch { deleteProblem = error.localizedDescription }
    }
}

/// One page: a picture of it, its title, then where it came from.
private struct ShowcaseTile: View {
    let entry: ShowcaseEntry
    let isNew: Bool
    let showsComputer: Bool
    @State private var picture: UIImage?

    var body: some View {
        let p = entry.page
        VStack(alignment: .leading, spacing: QI.Metric.space2) {
            shape.fill(QI.panel)
                .aspectRatio(4 / 5, contentMode: .fit)
                .overlay {
                    if let picture {
                        // From the top: that's where a page says what it is.
                        Image(uiImage: picture).resizable().scaledToFill()
                            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                            .transition(.opacity)
                    } else {
                        VStack(spacing: QI.Metric.space2) {
                            Image(systemName: p.symbol).font(.title)
                            if let name = p.typeName { Text(name).font(QI.Typo.secondary) }
                        }
                        .foregroundStyle(QI.textMuted)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(QI.separator, lineWidth: 1))
                .overlay(alignment: .topTrailing) {
                    if isNew {
                        Text("New").font(QI.Typo.badge).foregroundStyle(QI.onAccent)
                            .padding(.horizontal, 7).frame(height: 20).background(QI.accent, in: Capsule()).padding(QI.Metric.space2)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).font(.subheadline.weight(.semibold)).foregroundStyle(QI.text).lineLimit(2).multilineTextAlignment(.leading)
                Text(source).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
                Text(p.updatedAt, format: .relative(presentation: .named)).font(QI.Typo.secondary).foregroundStyle(QI.textMuted).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([isNew ? "New" : nil, p.typeName, p.title, p.summary, source].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
        .task(id: ShowcaseLogic.cacheName(p)) {
            picture = PageThumbnails.shared.held(p, on: entry.computer)
            guard picture == nil, let new = await PageThumbnails.shared.thumbnail(p, on: entry.computer), !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { picture = new }
        }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: QI.Metric.radiusCard, style: .continuous) }

    private var source: String {
        [entry.page.projectName ?? entry.page.agentTitle, showsComputer ? entry.computer.name : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
