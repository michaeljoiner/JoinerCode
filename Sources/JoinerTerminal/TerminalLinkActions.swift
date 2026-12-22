import AppKit
import JoinerProtocol
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// What a right-click or a hover can do with a link or path the terminal shows.
@MainActor
enum TerminalLinkActions {
    /// Files worth a preview on hover: pictures and PDFs.
    nonisolated static func isPreviewable(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .pdf)
    }

    /// A page the app can show itself: an HTML file or a web address.
    nonisolated static func isPage(_ url: URL) -> Bool {
        if url.isFileURL { return ["html", "htm", "svg"].contains(url.pathExtension.lowercased()) }
        return ["http", "https"].contains(url.scheme?.lowercased() ?? "") || isSaved(url)
    }

    /// A page in the Showcase, which only JoinerCode can open.
    nonisolated static func isSaved(_ url: URL) -> Bool { SavedPage.id(fromLink: url.absoluteString) != nil }

    /// The menu for `target`: Open, Open in JoinerCode for pages, Reveal in Finder for files, and Copy Path or
    /// Copy Link.
    static func menu(for target: LinkOpener.Target, openInApp: (@MainActor (URL) -> Void)? = nil) -> NSMenu {
        let menu = NSMenu()
        let isFile = target.url.isFileURL
        let openTitle = isFile && target.line != nil ? "Open in Editor" : "Open"
        if !isSaved(target.url) { menu.addItem(ActionItem(openTitle) { _ = LinkOpener.perform(target) }) }
        if let openInApp, isPage(target.url) {
            menu.addItem(ActionItem("Open in JoinerCode") { openInApp(target.url) })
        }
        if isFile {
            menu.addItem(ActionItem("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([target.url]) })
        }
        menu.addItem(.separator())
        let copyTitle = isFile ? "Copy Path" : "Copy Link"
        let text = isFile ? target.url.path(percentEncoded: false) : target.url.absoluteString
        menu.addItem(ActionItem(copyTitle) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        })
        return menu
    }

    /// A menu item that runs a closure.
    @MainActor final class ActionItem: NSMenuItem {
        private let run: @MainActor () -> Void

        init(_ title: String, _ run: @escaping @MainActor () -> Void) {
            self.run = run
            super.init(title: title, action: #selector(fire), keyEquivalent: "")
            target = self
        }

        required init(coder: NSCoder) { fatalError("not used") }

        @objc private func fire() { run() }
    }

    /// A Quick Look thumbnail of `url`, nil when there's none.
    nonisolated static func thumbnail(_ url: URL, size: CGSize, scale: CGFloat) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: scale, representationTypes: .thumbnail)
        let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
        return rep?.nsImage
    }
}

/// The preview card shown by a hovered picture path: the thumbnail and the file name.
final class TerminalLinkPreview: NSView {
    private let image = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    static let maxSide: CGFloat = 240

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.96).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        layer?.borderWidth = 1
        image.imageScaling = .scaleProportionallyUpOrDown
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = NSColor.white.withAlphaComponent(0.7)
        caption.lineBreakMode = .byTruncatingMiddle
        addSubview(image)
        addSubview(caption)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows `picture` for `name`; returns the card's size.
    func show(_ picture: NSImage, name: String) -> NSSize {
        let s = picture.size
        let k = min(1, Self.maxSide / max(1, max(s.width, s.height)))
        let fit = NSSize(width: max(60, (s.width * k).rounded()), height: max(40, (s.height * k).rounded()))
        image.image = picture
        image.frame = NSRect(x: 8, y: 8, width: fit.width, height: fit.height)
        caption.stringValue = name
        caption.frame = NSRect(x: 8, y: fit.height + 12, width: fit.width, height: 15)
        return NSSize(width: fit.width + 16, height: fit.height + 34)
    }
}
