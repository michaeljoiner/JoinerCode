import SwiftUI
import AppKit
import CoreVideo

/// Shows an Android device's live stream (see AndroidScreenHub) and, while the owner drives, sends the
/// mouse, wheel and keyboard to it: press, drag and release become touch down, move and up (so drags,
/// swipes and long presses work), the wheel scrolls, typing goes in as text, Return, Delete and the arrows
/// as keys, Escape and a right click are Back, a middle click is Home, and Command-V types the Mac's
/// clipboard. Frames are drawn as the decoder's IOSurface, so showing one costs no copy, and nothing is
/// drawn while the window is covered.
struct AndroidScreenView: NSViewRepresentable {
    let stream: AndroidScreenStream
    /// The part of the video to show (a folded foldable), video pixels; nil shows all of it.
    var crop: CGRect? = nil
    var driving: Bool
    var cornerRadius: CGFloat

    func makeNSView(context: Context) -> HostView {
        let v = HostView()
        update(v)
        return v
    }

    func updateNSView(_ v: HostView, context: Context) { update(v) }

    private func update(_ v: HostView) {
        v.stream = stream
        v.crop = crop
        v.driving = driving
        v.cornerRadius = cornerRadius
        v.refresh()
    }

    static func dismantleNSView(_ v: HostView, coordinator: ()) { v.stop() }

    final class HostView: NSView {
        let content = CALayer()
        private let id = UUID()
        private var touching = false
        /// Where the touch in progress last was, so one that is cut short ends where it is.
        private var lastPoint: CGPoint?
        private var occlusion: NSObjectProtocol?

        weak var stream: AndroidScreenStream? {
            didSet {
                guard stream !== oldValue else { return }
                oldValue?.removeConsumer(id)
                stream?.addConsumer(id) { [weak self] in self?.refresh() }
            }
        }

        var driving = false {
            didSet {
                guard driving != oldValue else { return }
                if driving { window?.makeFirstResponder(self) }
                else {
                    endTouch(at: nil)
                    if window?.firstResponder === self { window?.makeFirstResponder(nil) }
                }
            }
        }

        var cornerRadius: CGFloat = 0 { didSet { layer?.cornerRadius = cornerRadius } }
        var crop: CGRect? { didSet { if crop != oldValue { applyCrop() } } }

        private func applyCrop() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let crop, let v = stream?.videoSize { content.contentsRect = AndroidFoldCrop.contentsRect(crop, video: v) }
            else { content.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1) }
            CATransaction.commit()
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = NSColor.black.cgColor
            content.contentsGravity = .resizeAspect   // Never fill: that cuts an edge off.
            content.minificationFilter = .trilinear
            content.magnificationFilter = .linear
            layer?.addSublayer(content)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { driving }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { driving }

        func stop() {
            endTouch(at: nil)
            stream?.removeConsumer(id)
            if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
            occlusion = nil
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            content.frame = bounds
            CATransaction.commit()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            content.contentsScale = window?.backingScaleFactor ?? 2
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
            occlusion = nil
            content.contentsScale = window?.backingScaleFactor ?? 2
            if let window {
                occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                                   object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
                if driving { window.makeFirstResponder(self) }
            }
            refresh()
        }

        /// Hands the newest frame's surface to Core Animation, unless the window can't be seen.
        func refresh() {
            guard let image = stream?.latest, let window, window.occlusionState.contains(.visible),
                  let surface = CVPixelBufferGetIOSurface(image)?.takeUnretainedValue() else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            content.contents = surface
            CATransaction.commit()
        }

        // MARK: Input

        private func videoPoint(_ event: NSEvent, clamp: Bool) -> CGPoint? {
            guard let size = stream?.videoSize else { return nil }
            let p = convert(event.locationInWindow, from: nil)
            return AndroidPointMapper.videoPoint(p, view: bounds.size, video: size, crop: crop, fill: false, clamp: clamp)
        }

        override func mouseDown(with event: NSEvent) {
            guard driving, let stream, stream.canSendInput, let p = videoPoint(event, clamp: false) else { return super.mouseDown(with: event) }
            window?.makeFirstResponder(self)
            touching = true
            lastPoint = p
            stream.touch(.down, at: p)
        }

        override func mouseDragged(with event: NSEvent) {
            guard touching, let stream, let p = videoPoint(event, clamp: true) else { return super.mouseDragged(with: event) }
            lastPoint = p
            stream.touch(.move, at: p)
        }

        override func mouseUp(with event: NSEvent) {
            guard touching else { return super.mouseUp(with: event) }
            endTouch(at: videoPoint(event, clamp: true))
        }

        /// Ends a touch in progress at `p`, or where it last was when it is cut short (control released,
        /// view gone), so it doesn't turn into a swipe.
        private func endTouch(at p: CGPoint?) {
            guard touching else { return }
            touching = false
            if let end = p ?? lastPoint { stream?.touch(.up, at: end) }
            lastPoint = nil
        }

        override func rightMouseDown(with event: NSEvent) {
            guard driving, let stream, stream.canSendInput else { return super.rightMouseDown(with: event) }
            stream.press(.back)
        }

        override func otherMouseDown(with event: NSEvent) {
            guard driving, let stream, stream.canSendInput, event.buttonNumber == 2 else { return super.otherMouseDown(with: event) }
            stream.press(.home)
        }

        override func scrollWheel(with event: NSEvent) {
            guard driving, let stream, stream.canSendInput, let p = videoPoint(event, clamp: false) else { return super.scrollWheel(with: event) }
            let precise = event.hasPreciseScrollingDeltas
            // Android's vertical axis is positive for "show what is above", as macOS's delta is; its
            // horizontal axis is positive for right, the opposite of macOS's.
            stream.scroll(at: p, h: -AndroidPointMapper.notches(event.scrollingDeltaX, precise: precise),
                          v: AndroidPointMapper.notches(event.scrollingDeltaY, precise: precise))
        }

        override func keyDown(with event: NSEvent) {
            guard driving, let stream, stream.canSendInput else { return super.keyDown(with: event) }
            if let key = AndroidKey.forMacKey(event.keyCode) {
                stream.key(.down, key, repeatCount: event.isARepeat ? 1 : 0)
            } else if event.modifierFlags.isDisjoint(with: [.command, .control]), let text = AndroidKey.typedText(event.characters) {
                stream.type(text)
            } else {
                super.keyDown(with: event)
            }
        }

        override func keyUp(with event: NSEvent) {
            guard driving, let stream, let key = AndroidKey.forMacKey(event.keyCode) else { return super.keyUp(with: event) }
            stream.key(.up, key)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard driving, window?.firstResponder === self, let stream, stream.canSendInput,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v",
                  let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return super.performKeyEquivalent(with: event) }
            stream.type(text)
            return true
        }
    }
}
