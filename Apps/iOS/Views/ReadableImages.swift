import SwiftUI
import UIKit
import ImageIO
import JoinerProtocol
import JoinerCore

/// Fetches, downsamples and keeps the images of a transcript (owner pastes, tool screenshots).
/// Bytes come from the daemon one image at a time; each is shown at screen width, and the original
/// bytes stay in a small cache so the full screen viewer can decode a larger version.
@MainActor
final class ReadableImages {
    static let shared = ReadableImages()

    struct Source: Hashable, Sendable {
        var sessionID: SessionID
        var subagentID: String?
        var image: ReadableImage
        var key: String { "\(sessionID)/\(subagentID ?? "")/\(image.id)" }
    }

    private let shown = NSCache<NSString, UIImage>()
    private let bytes = NSCache<NSString, NSData>()
    private var loading: [String: Task<UIImage?, Never>] = [:]
    private var failed: Set<String> = []

    init() {
        shown.totalCostLimit = 48 << 20
        bytes.totalCostLimit = 40 << 20
    }

    /// Longest edge, in pixels, of the version shown inline (a phone screen is about 1200 px wide).
    nonisolated static let inlinePixels = 1200
    nonisolated static let fullPixels = 3000

    func cached(_ s: Source) -> UIImage? { shown.object(forKey: s.key as NSString) }

    func didFail(_ s: Source) -> Bool { failed.contains(s.key) }

    func load(_ s: Source, store: ClientStore) async -> UIImage? {
        if let hit = cached(s) { return hit }
        let key = s.key
        if let task = loading[key] { return await task.value }
        let task = Task<UIImage?, Never> { [weak self] in
            guard let json = try? await store.request(
                .readableImage(sessionID: s.sessionID, subagentID: s.subagentID, imageID: s.image.id),
                timeout: .seconds(30)) else { return nil }
            // The JSON parse, the base64 decode and the downsample all run off the main actor.
            let decoded = await Task.detached(priority: .userInitiated) { () -> (Data, UIImage)? in
                guard let reply = try? JoinerWire.decoder.decode(ReadableImageData.self, from: Data(json.utf8)),
                      let data = Data(base64Encoded: reply.data),
                      let image = Self.downsample(data, maxPixels: Self.inlinePixels) else { return nil }
                return (data, image)
            }.value
            guard let (data, image) = decoded else { return nil }
            self?.bytes.setObject(data as NSData, forKey: key as NSString, cost: data.count)
            self?.shown.setObject(image, forKey: key as NSString, cost: Self.cost(image))
            return image
        }
        loading[key] = task
        let image = await task.value
        loading[key] = nil
        if image == nil { failed.insert(key) } else { failed.remove(key) }
        return image
    }

    /// A larger decode for the full screen viewer; falls back to the inline image when the bytes were evicted.
    func large(_ s: Source) async -> UIImage? {
        guard let data = bytes.object(forKey: s.key as NSString) as Data? else { return cached(s) }
        let image = await Task.detached(priority: .userInitiated) {
            Self.downsample(data, maxPixels: Self.fullPixels)
        }.value
        return image ?? cached(s)
    }

    nonisolated private static func cost(_ image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }

    /// Decodes at most `maxPixels` on the longest edge without inflating the full bitmap first.
    nonisolated static func downsample(_ data: Data, maxPixels: Int) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary) else { return nil }
        let thumb: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumb as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// A row of pictures from one turn. One picture is shown larger than several side by side.
struct ReadableImageStrip: View {
    var sessionID: SessionID
    var subagentID: String?
    var images: [ReadableImage]
    var trailing = false

    var body: some View {
        let single = images.count == 1
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(images) { img in
                    ReadableImageView(source: .init(sessionID: sessionID, subagentID: subagentID, image: img),
                                      height: single ? 230 : 150)
                }
            }
            .frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(trailing ? .trailing : .leading)
    }
}

/// Every picture of the conversation on screen, in order. Set by the reader so a tapped picture opens
/// a gallery that swipes through all of them.
private struct ImageGalleryKey: EnvironmentKey {
    static let defaultValue: [ReadableImages.Source] = []
}

extension EnvironmentValues {
    var imageGallery: [ReadableImages.Source] {
        get { self[ImageGalleryKey.self] }
        set { self[ImageGalleryKey.self] = newValue }
    }
}

/// One picture. Reserves its box from the known width and height, so loading doesn't move the rows below.
struct ReadableImageView: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    @Environment(\.imageGallery) private var gallery
    var source: ReadableImages.Source
    var height: CGFloat
    @State private var image: UIImage?
    @State private var failed = false
    @State private var viewing = false

    private var aspect: CGFloat {
        if let w = source.image.width, let h = source.image.height, w > 0, h > 0 { return CGFloat(w) / CGFloat(h) }
        return image.map { $0.size.width / max(1, $0.size.height) } ?? 4.0 / 3.0
    }

    var body: some View {
        let width = min(max(60, height * aspect), 300)
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(JC.surface)
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else if failed {
                VStack(spacing: 4) {
                    Image(systemName: "photo.badge.exclamationmark").font(.title3)
                    Text("Couldn't load").font(.caption2)
                }
                .foregroundStyle(JC.text2)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: width, height: height)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(JC.line))
        .contentShape(Rectangle())
        .onTapGesture {
            if image != nil { viewing = true }
            else if failed { failed = false; Task { await load() } }
        }
        .task(id: source.key) { await load() }
        .fullScreenCover(isPresented: $viewing) {
            let all = gallery.contains(source) ? gallery : [source]
            ReadableImageViewer(sources: all, start: all.firstIndex(of: source) ?? 0, fallback: image)
        }
        .accessibilityLabel("Image")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(image != nil ? "Opens it full screen" : "")
    }

    private func load() async {
        if let hit = ReadableImages.shared.cached(source) { image = hit; return }
        guard let store = computer?.store else { return }
        image = await ReadableImages.shared.load(source, store: store)
        failed = image == nil
    }
}

/// Full screen pictures of the conversation: swipe sideways between them, pinch or double tap to zoom,
/// swipe down or tap outside the picture to close. Only the shown picture and its neighbors are decoded.
struct ReadableImageViewer: View {
    @Environment(\.dismiss) private var dismiss
    var sources: [ReadableImages.Source]
    var start: Int
    var fallback: UIImage?
    @State private var current: Int?
    @State private var zoomed = false

    init(sources: [ReadableImages.Source], start: Int, fallback: UIImage?) {
        self.sources = sources
        self.start = start
        self.fallback = fallback
        _current = State(initialValue: start)
    }

    var body: some View {
        let shown = current ?? start
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(sources.indices, id: \.self) { i in
                            ViewerPage(source: sources[i], fallback: i == start ? fallback : nil,
                                       mode: i == shown ? .current : abs(i - shown) == 1 ? .near : .far,
                                       onZoom: { if i == shown { zoomed = $0 } }, onClose: { dismiss() })
                                .frame(width: geo.size.width, height: geo.size.height)
                                .id(i)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $current)
                .scrollIndicators(.hidden)
                .scrollDisabled(zoomed)
                .onChange(of: current) { zoomed = false }
            }
            .ignoresSafeArea()
            HStack {
                if sources.count > 1 {
                    Text("\(shown + 1) of \(sources.count)")
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 12).frame(height: 34)
                        .glassEffect(.regular, in: .capsule)
                        .foregroundStyle(JC.text)
                        .accessibilityLabel("Image \(shown + 1) of \(sources.count)")
                }
                Spacer(minLength: 0)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .foregroundStyle(JC.text)
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 16).padding(.top, 8)
        }
    }
}

private struct ViewerPage: View {
    enum Mode: Int { case far, near, current }

    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var source: ReadableImages.Source
    var fallback: UIImage?
    var mode: Mode
    var onZoom: (Bool) -> Void
    var onClose: () -> Void
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let shown = image ?? (mode == .far ? nil : fallback) {
                ZoomableImage(image: shown, onZoom: onZoom, onTapOutside: onClose, onDismiss: onClose)
            } else if mode != .far {
                ProgressView().tint(.white)
            }
        }
        .task(id: mode) {
            switch mode {
            case .far:
                image = nil
            case .near:
                if image == nil { image = await inline() }
            case .current:
                if image == nil { image = await inline() }
                if let big = await ReadableImages.shared.large(source) { image = big }
            }
        }
    }

    private func inline() async -> UIImage? {
        if let hit = ReadableImages.shared.cached(source) { return hit }
        guard let store = computer?.store else { return nil }
        return await ReadableImages.shared.load(source, store: store)
    }
}

/// A scroll view that lays its picture out whenever its size is known, which can be after the first update.
private final class FitScrollView: UIScrollView {
    var onLayout: ((UIScrollView) -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?(self)
    }
}

private struct ZoomableImage: UIViewRepresentable {
    var image: UIImage
    var onZoom: (Bool) -> Void
    var onTapOutside: () -> Void
    var onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = FitScrollView()
        let coordinator = context.coordinator
        scroll.delegate = coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        // Vertical bounce at rest is what a swipe down to close reads from; sideways drags go to the pager.
        scroll.alwaysBounceVertical = true
        scroll.alwaysBounceHorizontal = false
        scroll.backgroundColor = .clear
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        scroll.addSubview(view)
        coordinator.imageView = view
        let double = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(double)
        let single = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.singleTap(_:)))
        single.require(toFail: double)
        scroll.addGestureRecognizer(single)
        scroll.onLayout = { [coordinator] s in coordinator.layout(s) }
        coordinator.update(onZoom: onZoom, onTapOutside: onTapOutside, onDismiss: onDismiss)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.update(onZoom: onZoom, onTapOutside: onTapOutside, onDismiss: onDismiss)
        if context.coordinator.imageView?.image !== image { context.coordinator.imageView?.image = image }
        scroll.setNeedsLayout()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        var imageView: UIImageView?
        private var onZoom: ((Bool) -> Void)?
        private var onTapOutside: (() -> Void)?
        private var onDismiss: (() -> Void)?
        private var laidOut = CGSize.zero
        private var laidOutImage = CGSize.zero

        func update(onZoom: @escaping (Bool) -> Void, onTapOutside: @escaping () -> Void, onDismiss: @escaping () -> Void) {
            self.onZoom = onZoom
            self.onTapOutside = onTapOutside
            self.onDismiss = onDismiss
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            center(scrollView)
            onZoom?(scrollView.zoomScale > 1.01)
        }

        /// Swipe down at rest: pulled past the top far enough closes the viewer.
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if scrollView.zoomScale <= 1.01, scrollView.contentOffset.y < -90 { onDismiss?() }
        }

        /// Fits the picture to the screen; keeps the zoom when neither the screen nor the picture changed.
        func layout(_ scroll: UIScrollView) {
            guard let view = imageView, let image = view.image, scroll.bounds.size != .zero else { return }
            guard laidOut != scroll.bounds.size || laidOutImage != image.size || view.frame.size == .zero else {
                center(scroll)
                return
            }
            laidOut = scroll.bounds.size
            laidOutImage = image.size
            scroll.zoomScale = 1
            let fit = min(scroll.bounds.width / max(1, image.size.width), scroll.bounds.height / max(1, image.size.height))
            view.frame = CGRect(x: 0, y: 0, width: image.size.width * fit, height: image.size.height * fit)
            scroll.contentSize = view.frame.size
            center(scroll)
        }

        private func center(_ scroll: UIScrollView) {
            guard let view = imageView else { return }
            let dx = max(0, (scroll.bounds.width - view.frame.width) / 2)
            let dy = max(0, (scroll.bounds.height - view.frame.height) / 2)
            if view.frame.origin != CGPoint(x: dx, y: dy) { view.frame.origin = CGPoint(x: dx, y: dy) }
        }

        /// A tap anywhere that isn't on the picture itself closes. The picture's frame already includes
        /// the zoom and the scroll offset, and the tap is measured in the same space.
        @objc func singleTap(_ g: UITapGestureRecognizer) {
            guard let scroll = g.view as? UIScrollView, let view = imageView else { return }
            if !view.frame.contains(g.location(in: scroll)) { onTapOutside?() }
        }

        @objc func doubleTap(_ g: UITapGestureRecognizer) {
            guard let scroll = g.view as? UIScrollView else { return }
            if scroll.zoomScale > 1.01 { scroll.setZoomScale(1, animated: true); return }
            let p = g.location(in: imageView)
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}
