import SwiftUI
import AppKit
import JoinerProtocol
import JoinerCore

/// Which picture the viewer shows out of the Images panel's list, in the grid's order. Stepping past
/// either end wraps around. Pure and value typed, so it is tested without a window.
struct ImageViewerState: Equatable, Sendable {
    let session: SessionID
    let images: [AgentImage]
    private(set) var index: Int

    /// Nil when `images` is empty or doesn't hold `selected`.
    init?(session: SessionID, images: [AgentImage], selected id: String) {
        guard let i = images.firstIndex(where: { $0.id == id }) else { return nil }
        self.session = session
        self.images = images
        index = i
    }

    var current: AgentImage { images[index] }

    /// More than one picture, so the arrows and chevrons have somewhere to go.
    var canStep: Bool { images.count > 1 }

    /// "3 of 12".
    var position: String { "\(index + 1) of \(images.count)" }

    /// Moves `delta` pictures along, wrapping past either end.
    mutating func step(_ delta: Int) {
        index = Self.wrapped(index + delta, count: images.count)
    }

    /// The pictures either side of the current one, to decode ahead of a step.
    var neighbors: [AgentImage] {
        guard canStep else { return [] }
        let next = Self.wrapped(index + 1, count: images.count), previous = Self.wrapped(index - 1, count: images.count)
        return (next == previous ? [next] : [next, previous]).map { images[$0] }
    }

    static func wrapped(_ i: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((i % count) + count) % count
    }
}

/// The viewer over the whole window while a picture is open (`AgentImageCenter.viewer`).
struct ImageViewerHost: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let state = AgentImageCenter.shared.viewer {
            ImageViewer(state: state, store: model.store).transition(.opacity)
        }
    }
}

/// One picture large over a dark backdrop, scaled to fit. Left and right arrows (or the chevrons, or
/// a swipe) step through the panel's pictures; Esc, the close button or a click on the backdrop closes.
private struct ImageViewer: View {
    let state: ImageViewerState
    let store: ClientStore
    @State private var picture: NSImage?
    @State private var url: URL?
    @State private var failed = false
    @State private var keys: Any?

    private var image: AgentImage { state.current }

    var body: some View {
        ZStack {
            Color.black.opacity(0.94)
                .contentShape(Rectangle())
                .onTapGesture { Self.close() }
                .accessibilityHidden(true)
            stage
                .padding(.horizontal, JC.z(76))
                .padding(.top, JC.z(64))
                .padding(.bottom, JC.z(64))
            if state.canStep {
                HStack {
                    chevron("chevron.left", label: "Previous image", delta: -1)
                    Spacer()
                    chevron("chevron.right", label: "Next image", delta: 1)
                }
                .padding(.horizontal, JC.z(18))
            }
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                caption
            }
            .padding(.horizontal, JC.z(18))
            .padding(.top, JC.z(30))
            .padding(.bottom, JC.z(20))
        }
        .ignoresSafeArea()
        .task(id: image.id) { await load() }
        .onAppear { keys = Self.monitorKeys() }
        .onDisappear { if let keys { NSEvent.removeMonitor(keys) }; keys = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Image viewer")
    }

    @ViewBuilder
    private var stage: some View {
        if let picture {
            Image(nsImage: picture).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .contextMenu { actions }
                .accessibilityLabel("\(image.source.title) image, \(state.position)")
        } else if failed {
            Label("Unavailable", systemImage: "photo").font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private var topBar: some View {
        HStack(spacing: JC.z(8)) {
            Spacer()
            Button { if let url { AgentImageActions.copy(url) } } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(ViewerButtonStyle()).disabled(url == nil).help("Copy")
                .accessibilityLabel("Copy")
            Button { if let url { AgentImageActions.reveal(url) } } label: { Image(systemName: "folder") }
                .buttonStyle(ViewerButtonStyle()).disabled(url == nil).help("Reveal in Finder")
                .accessibilityLabel("Reveal in Finder")
            Button { Self.close() } label: { Image(systemName: "xmark") }
                .buttonStyle(ViewerButtonStyle()).help("Close (Esc)")
                .accessibilityLabel("Close")
        }
        .overlay {
            Text(state.position)
                .font(JC.ui(JC.Size.body, weight: .medium)).monospacedDigit()
                .foregroundStyle(JC.secondaryStrong)
        }
    }

    private var caption: some View {
        HStack(spacing: JC.z(6)) {
            Image(systemName: image.source.symbol).font(JC.ui(JC.Size.caption))
            Text(image.source.title)
            if let name = image.path.map({ URL(fileURLWithPath: $0).lastPathComponent }) {
                Text(name).foregroundStyle(JC.secondary).truncationMode(.middle)
            }
            Text(AgentImageActions.time(image.at)).foregroundStyle(JC.secondary).monospacedDigit()
        }
        .font(JC.ui(JC.Size.bodySmall))
        .foregroundStyle(JC.secondaryStrong)
        .lineLimit(1)
        .padding(.horizontal, JC.z(12))
        .padding(.vertical, JC.z(6))
        .background(Capsule().fill(Color.white.opacity(0.07)))
    }

    @ViewBuilder
    private var actions: some View {
        Button("Copy") { if let url { AgentImageActions.copy(url) } }.disabled(url == nil)
        Button("Reveal in Finder") { if let url { AgentImageActions.reveal(url) } }.disabled(url == nil)
    }

    private func chevron(_ symbol: String, label: String, delta: Int) -> some View {
        Button { Self.step(delta) } label: { Image(systemName: symbol) }
            .buttonStyle(ViewerButtonStyle(size: 40))
            .help(label)
            .accessibilityLabel(label)
    }

    /// Shows what is cached at once (the thumbnail at worst), then the full picture decoded off the
    /// main actor, then decodes the neighbors so a step lands on a ready picture.
    private func load() async {
        let cache = AgentImageCache.shared
        let session = state.session
        picture = cache.cachedDisplay(image, session: session) ?? cache.cachedThumbnail(image, session: session)
        failed = false
        // A step while this waited cancels it: what it got belongs to the previous picture.
        let file = await cache.file(image, session: session, store: store)
        guard !Task.isCancelled else { return }
        url = file
        let full = await cache.display(image, session: session, store: store)
        guard !Task.isCancelled else { return }
        if let full { picture = full } else if picture == nil { failed = true }
        for n in state.neighbors where !Task.isCancelled {
            _ = await cache.display(n, session: session, store: store)
        }
    }

    static func step(_ delta: Int) {
        AgentImageCenter.shared.viewer?.step(delta)
    }

    static func close() {
        withAnimation(.easeOut(duration: 0.15)) { AgentImageCenter.shared.viewer = nil }
        TerminalPool.shared.requestFocus()
    }

    /// Arrow keys, Esc and trackpad swipes while the viewer is open, whatever has the keyboard (the
    /// terminal keeps first responder under the overlay). Installed on open, removed on close.
    private static func monitorKeys() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .swipe]) { event in
            let took = MainActor.assumeIsolated { handle(event) }
            return took ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        // A sheet or a panel keeps its own keys.
        guard let window = event.window, !(window is NSPanel), window.attachedSheet == nil else { return false }
        if event.type == .swipe {
            guard event.deltaX != 0 else { return false }
            step(event.deltaX > 0 ? -1 : 1)
            return true
        }
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        switch event.keyCode {
        case 123: step(-1)
        case 124: step(1)
        case 53: close()
        default: return false
        }
        return true
    }
}

/// A round dark button over the viewer's backdrop.
private struct ViewerButtonStyle: ButtonStyle {
    var size: CGFloat = 30
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(JC.ui(size > 30 ? JC.Size.heading : JC.Size.body, weight: .semibold))
            .foregroundStyle(enabled ? Color.white.opacity(0.88) : Color.white.opacity(0.3))
            .frame(width: JC.z(size), height: JC.z(size))
            .background(Circle().fill(Color.white.opacity(configuration.isPressed ? 0.2 : 0.1)))
            .contentShape(Circle())
    }
}
