import SwiftUI
import AppKit
import JoinerProtocol
import JoinerCore
import JoinerTerminal

/// Side panel: the current agent's pictures, newest first. What the owner attached, and what the
/// agent produced or looked at (simulator and emulator screenshots from JoinerCode's tools, image
/// files it read). Click to open it large in the window's viewer, drag out to Finder, right-click to
/// copy, reveal or paste into the agent's terminal.
struct ImagesPanel: View {
    @Environment(AppModel.self) private var model
    let session: Session?

    var body: some View {
        if let session {
            ImagesPanelContent(session: session, feed: AgentImageCenter.shared.feed(for: session.id, store: model.store))
                .id(session.id)
        } else {
            EmptyStateView(text: "No agent selected").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct ImagesPanelContent: View {
    @Environment(AppModel.self) private var model
    let session: Session
    let feed: AgentImageFeed

    var body: some View {
        let list = feed.images
        VStack(alignment: .leading, spacing: JC.z(12)) {
            HStack(spacing: JC.z(8)) {
                Text("Images").font(JC.ui(JC.Size.heading, weight: .semibold))
                Spacer()
                if !list.isEmpty { InfoChip { Text("\(list.count)") } }
            }
            if list.isEmpty {
                empty
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: JC.z(132), maximum: JC.z(220)), spacing: JC.z(10))],
                              alignment: .leading, spacing: JC.z(12)) {
                        ForEach(list) { image in
                            ImageTile(image: image, session: session.id, store: model.store,
                                      open: { open(image, in: list) }, send: { send($0) })
                        }
                    }
                    if feed.hasEarlier {
                        Button("Show earlier") { Task { await feed.loadEarlier() } }
                            .settingsButton().padding(.top, JC.z(8))
                    }
                }
                .scrollIndicators(.never)
                .frame(maxHeight: .infinity)
            }
        }
        .padding(JC.z(16))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Open means looked at: nothing here counts as new.
        .onAppear { feed.markSeen() }
        .onChange(of: feed.unseen) { _, n in if n > 0 { feed.markSeen() } }
    }

    private var empty: some View {
        let text = feed.available == false
            ? "This agent's transcript can't be read, so its pictures can't be listed."
            : "Pictures you attach and screenshots the agent takes or opens show up here."
        return EmptyStateView(text: text).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Opens the window's viewer on `image`, stepping through the grid's pictures in its order.
    private func open(_ image: AgentImage, in list: [AgentImage]) {
        guard let state = ImageViewerState(session: session.id, images: list, selected: image.id) else { return }
        withAnimation(.easeOut(duration: 0.15)) { AgentImageCenter.shared.viewer = state }
    }

    /// Pastes the picture's path into the agent's terminal, where Claude Code attaches it, and gives
    /// the terminal the keyboard to finish the message.
    private func send(_ url: URL) {
        if TerminalPool.shared.paste(TerminalPaste.escaped(url.path) + " ", runKey: session.runKey) {
            TerminalPool.shared.requestFocus()
        } else {
            TerminalSound.beep()
        }
    }
}

/// One picture: its thumbnail, who it came from and when.
private struct ImageTile: View {
    let image: AgentImage
    let session: SessionID
    let store: ClientStore
    let open: () -> Void
    let send: (URL) -> Void
    @State private var thumbnail: NSImage?
    @State private var url: URL?
    @State private var failed = false
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: JC.z(6)) {
            ZStack {
                RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(JC.Fill.inset)
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                        .padding(JC.z(4))
                } else if failed {
                    Label("Unavailable", systemImage: "photo").font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: JC.z(150))
            .clipShape(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous)
                .strokeBorder(hover ? Color.white.opacity(0.22) : JC.Fill.hairline, lineWidth: 1))
            HStack(spacing: JC.z(5)) {
                Image(systemName: image.source.symbol).font(JC.ui(JC.Size.micro))
                Text(image.source.title)
                Spacer(minLength: 2)
                Text(AgentImageActions.time(image.at)).monospacedDigit()
            }
            .font(JC.ui(JC.Size.caption))
            .foregroundStyle(JC.secondary)
            .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { open() }
        .onDrag { url.flatMap { NSItemProvider(contentsOf: $0) } ?? NSItemProvider() }
        .contextMenu {
            Button("Open") { open() }
            Divider()
            Button("Copy") { if let url { AgentImageActions.copy(url) } }.disabled(url == nil)
            Button("Reveal in Finder") { if let url { AgentImageActions.reveal(url) } }.disabled(url == nil)
            Divider()
            Button("Send to Agent") { if let url { send(url) } }.disabled(url == nil)
        }
        .help("\(image.source.title), \(image.at.formatted(date: .abbreviated, time: .shortened)). Click to open, drag to Finder.")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .task(id: image.id) { await load() }
    }

    private func load() async {
        let cache = AgentImageCache.shared
        if let hit = cache.cachedThumbnail(image, session: session) { thumbnail = hit }
        url = await cache.file(image, session: session, store: store)
        if thumbnail == nil { thumbnail = await cache.thumbnail(image, session: session, store: store) }
        failed = thumbnail == nil
    }

}

/// What the grid's tiles and the viewer share: the time label and the Copy and Reveal actions.
@MainActor
enum AgentImageActions {
    /// "14:05" today, "Nov 12, 14:05" before.
    static func time(_ d: Date, now: Date = .now) -> String {
        Calendar.current.isDate(d, inSameDayAs: now)
            ? d.formatted(date: .omitted, time: .shortened)
            : d.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// The file (Finder pastes it) and the picture (an image editor pastes that).
    static func copy(_ url: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        var items: [any NSPasteboardWriting] = [url as NSURL]
        if let picture = NSImage(contentsOf: url) { items.append(picture) }
        pb.writeObjects(items)
    }

    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// A dot with the count of new pictures on the header's Images button while the panel is closed.
struct ImagesBadge: View {
    @Environment(AppModel.self) private var model
    let sessionID: SessionID

    var body: some View {
        // The center makes the feed once (it starts following the transcript then) and keeps it.
        let n = AgentImageCenter.shared.feed(for: sessionID, store: model.store).unseen
        Group {
            if n > 0 {
                Text(n > 9 ? "9+" : "\(n)")
                    .font(JC.ui(JC.Size.micro, weight: .bold)).monospacedDigit()
                    .foregroundStyle(JC.blueInk)
                    .padding(.horizontal, JC.z(4))
                    .frame(minWidth: JC.z(14), minHeight: JC.z(14))
                    .background(Capsule().fill(JC.blue))
                    .offset(x: JC.z(5), y: -JC.z(3))
                    .accessibilityLabel("\(n) new image\(n == 1 ? "" : "s")")
                    .allowsHitTesting(false)
            }
        }
    }
}
