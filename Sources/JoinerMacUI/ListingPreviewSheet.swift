import SwiftUI
import AppKit
import JoinerProtocol

/// What `listing_preview` (or the Store screen) asks to show. Fields left nil come from `.joiner/store`.
struct ListingPreviewRequest: Identifiable, Equatable {
    var id = UUID()
    var projectID: String
    var locale: String?
    var name: String?
    var subtitle: String?
    var description: String?
    var screenshotPaths: [String] = []
}

/// The App Store product page as text and pictures, built from local files. Keywords never show on the
/// store page, so they appear only as a footnote with their byte budget.
struct ListingPreviewContent: Equatable {
    var locale: String
    var name: String
    var subtitle: String
    var promotionalText: String
    var description: String
    var whatsNew: String
    var keywordBytes: Int
    /// Screenshots in upload order, grouped by device folder.
    var groups: [Group]
    var hasListing: Bool

    struct Group: Equatable, Identifiable { var device: String; var shots: [StoreShot]; var id: String { device } }

    static let keywordLimit = 100
    /// About three lines of description show before "more".
    static func folded(_ text: String, lines: Int = 3, charsPerLine: Int = 46) -> (text: String, truncated: Bool) {
        var out: [String] = []
        for para in text.components(separatedBy: "\n") {
            var line = ""
            for word in para.split(separator: " ") {
                if line.isEmpty { line = String(word) }
                else if line.count + 1 + word.count <= charsPerLine { line += " " + word }
                else { out.append(line); line = String(word); if out.count == lines { return (out.joined(separator: "\n"), true) } }
            }
            out.append(line)
            if out.count >= lines { return (out.prefix(lines).joined(separator: "\n"), out.count > lines || text.components(separatedBy: "\n").count > lines) }
        }
        return (out.joined(separator: "\n"), false)
    }

    static func build(request r: ListingPreviewRequest, root: String, shots: [StoreShot], listing: [String: [String: String]],
                      fallbackName: String) -> ListingPreviewContent {
        let locale = r.locale ?? listing.keys.sorted().first ?? "en-US"
        let entry = listing[locale] ?? [:]
        var groups: [Group] = []
        if r.screenshotPaths.isEmpty {
            var order: [String] = [], map: [String: [StoreShot]] = [:]
            for s in shots where s.locale == locale { if map[s.device] == nil { order.append(s.device) }; map[s.device, default: []].append(s) }
            groups = order.map { Group(device: $0, shots: map[$0] ?? []) }
        } else {
            let list = r.screenshotPaths.enumerated().map { i, p in
                StoreShot(id: p, locale: locale, device: "Given", name: (p as NSString).lastPathComponent, path: p, caption: nil)
            }
            groups = [Group(device: "Screenshots in the order you gave", shots: list)]
        }
        return ListingPreviewContent(
            locale: locale, name: r.name ?? entry["name"].flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName,
            subtitle: r.subtitle ?? entry["subtitle"] ?? "", promotionalText: entry["promotionalText"] ?? "",
            description: r.description ?? entry["description"] ?? "", whatsNew: entry["whatsNew"] ?? "",
            keywordBytes: (entry["keywords"] ?? "").utf8.count, groups: groups,
            hasListing: !entry.isEmpty || r.name != nil || r.description != nil)
    }
}

struct ListingPreviewSheet: View {
    let project: Project
    let request: ListingPreviewRequest
    let shots: [StoreShot]
    let listing: [String: [String: String]]
    @Environment(\.dismiss) private var dismiss
    @State private var device: String?
    @State private var expanded = false

    private var content: ListingPreviewContent {
        .build(request: request, root: project.rootPath, shots: shots, listing: listing, fallbackName: project.name)
    }

    var body: some View {
        let c = content
        let group = c.groups.first { $0.device == device } ?? c.groups.first
        let fold = ListingPreviewContent.folded(c.description)
        VStack(spacing: 0) {
            HStack {
                Text("App Store preview · \(c.locale)").font(JC.ui(JC.Size.heading, weight: .semibold))
                StudioChip(text: "Local draft")
                Spacer()
                StudioButton(title: "Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 14) {
                        ProjectTile(name: project.name, colorHex: project.colorHex, size: 72, radius: 16, rootPath: project.rootPath)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(c.name).font(JC.ui(JC.Size.title, weight: .bold)).lineLimit(2)
                            Text(c.subtitle.isEmpty ? "No subtitle" : c.subtitle).font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                            Text("No ratings yet").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                        }
                        Spacer(minLength: 0)
                        Text("Get").font(JC.ui(JC.Size.body, weight: .bold)).foregroundStyle(JC.blue)
                            .padding(.horizontal, 20).frame(height: 28).background(Capsule().fill(JC.blue.opacity(0.16)))
                    }
                    if !c.promotionalText.isEmpty {
                        Text(c.promotionalText).font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondaryStrong)
                    }
                    if c.groups.count > 1 {
                        StudioTabs(items: c.groups.map { ($0.device, $0.device) }, selection: Binding(get: { group?.device ?? "" }, set: { device = $0 }))
                    } else if let g = group, c.groups.count == 1 {
                        SectionLabel(g.device)
                    }
                    if let g = group, !g.shots.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 12) { ForEach(g.shots) { ShotThumb(shot: $0, width: 150, height: 300) } }.padding(.bottom, 4)
                        }
                        .scrollIndicators(.never)
                    } else {
                        Text("No screenshots for \(c.locale) yet. Capture them from the Store screen.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        SectionLabel("Description")
                        if c.description.isEmpty {
                            Text("No description yet.").font(JC.ui(JC.Size.bodySmall)).foregroundStyle(JC.secondary)
                        } else {
                            Text(expanded || !fold.truncated ? c.description : fold.text + "…").font(JC.ui(JC.Size.body)).textSelection(.enabled)
                            if fold.truncated {
                                Button(expanded ? "less" : "more") { expanded.toggle() }.buttonStyle(.plain).foregroundStyle(JC.blue).font(JC.ui(JC.Size.bodySmall))
                            }
                        }
                    }
                    if !c.whatsNew.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            SectionLabel("What's new")
                            Text(c.whatsNew).font(JC.ui(JC.Size.body)).textSelection(.enabled)
                        }
                    }
                    Text("Keywords are not shown on the App Store. Budget used: \(c.keywordBytes) of \(ListingPreviewContent.keywordLimit) bytes.")
                        .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                    if !c.hasListing {
                        Text("No listing text yet. Use Edit listing, or ask an agent to run store_listing_write.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.amberText)
                    }
                }
                .padding(.horizontal, 22).padding(.bottom, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 620, height: 680)
    }
}

/// Edit the local listing draft and captions for one locale. Saves to `.joiner/store`; the live listing
/// only changes through Upload.
struct ListingEditorSheet: View {
    let project: Project
    let locale: String
    let initial: [String: String]
    let captions: [String]
    var onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var fields: [String: String] = [:]
    @State private var captionText = ""
    @State private var error: String?

    private static let limits: [(key: String, title: String, limit: Int, tall: Bool)] = [
        ("name", "Name", 30, false), ("subtitle", "Subtitle", 30, false), ("keywords", "Keywords (bytes)", 100, false),
        ("promotionalText", "Promotional text", 170, true), ("description", "Description", 4000, true), ("whatsNew", "What's new", 4000, true),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Edit listing · \(locale)").font(JC.ui(JC.Size.heading, weight: .semibold))
                Spacer()
                StudioButton(title: "Cancel") { dismiss() }
                StudioButton(title: "Save", filled: JC.blue) { save() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Self.limits, id: \.key) { f in
                        let value = fields[f.key] ?? ""
                        let used = f.key == "keywords" ? value.utf8.count : value.count
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(f.title).font(JC.ui(JC.Size.small, weight: .semibold))
                                Spacer()
                                Text("\(used)/\(f.limit)").font(JC.mono(JC.Size.caption)).foregroundStyle(used > f.limit ? JC.redText : JC.secondary)
                            }
                            if f.tall {
                                TextEditor(text: binding(f.key)).font(JC.ui(JC.Size.bodySmall)).scrollContentBackground(.hidden)
                                    .frame(height: f.key == "description" ? 150 : 64).padding(6)
                                    .background(RoundedRectangle(cornerRadius: JC.Radius.row).fill(JC.Fill.control))
                            } else {
                                TextField("", text: binding(f.key)).settingsField()
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Captions, one per screenshot in order").font(JC.ui(JC.Size.small, weight: .semibold))
                            Spacer()
                            Text("\(captionLines.count) captions").font(JC.mono(JC.Size.caption)).foregroundStyle(JC.secondary)
                        }
                        TextEditor(text: $captionText).font(JC.ui(JC.Size.bodySmall)).scrollContentBackground(.hidden).frame(height: 96).padding(6)
                            .background(RoundedRectangle(cornerRadius: JC.Radius.row).fill(JC.Fill.control))
                        Text("Under \(StoreFiles.captionLimit) characters each so they fit when framed.").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                    }
                    if let error { Text(error).font(JC.ui(JC.Size.small)).foregroundStyle(JC.redText) }
                }
                .padding(.horizontal, 20).padding(.bottom, 20)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 560, height: 640)
        .onAppear { fields = initial; captionText = captions.joined(separator: "\n") }
    }

    private var captionLines: [String] {
        captionText.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { fields[key] ?? "" }, set: { fields[key] = $0 })
    }

    private func save() {
        do {
            try StoreFiles.writeListing(root: project.rootPath, locale: locale, fields: fields)
            try StoreFiles.writeCaptions(root: project.rootPath, locale: locale, captions: captionLines)
            onSaved()
            dismiss()
        } catch { self.error = "Could not save: \(error.localizedDescription)" }
    }
}
