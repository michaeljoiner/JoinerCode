import AppKit
import SwiftUI

/// Scroll bars across the app appear only while scrolling, even when System Settings shows them always
/// (a mouse connected): always-on bars beside panels and transcripts read as clutter. Set in the
/// app's argument domain before any window is made, so nothing is saved and a launch argument
/// (`-AppleShowScrollBars Always`) still wins. The terminal draws its own scrollback and has no
/// NSScrollView, so it isn't affected.
public enum OverlayScrollers {
    static let key = "AppleShowScrollBars"
    static let value = "WhenScrolling"

    /// The argument domain with overlay scrollers added, unless it already names a style.
    static func domain(adding to: [String: Any]) -> [String: Any] {
        guard to[key] == nil else { return to }
        var d = to
        d[key] = value
        return d
    }

    @MainActor public static func install(_ defaults: UserDefaults = .standard) {
        let current = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        guard current[key] == nil else { return }
        defaults.setVolatileDomain(domain(adding: current), forName: UserDefaults.argumentDomain)
    }
}

/// Belt and braces for a read-only transcript (`TranscriptView`): inside a scroll view's content, sets
/// that scroll view to overlay scroll bars, and again whenever the system's preference changes (AppKit
/// resets the style then). For when the app-wide setting came too late (something asked AppKit for the
/// style before it was installed).
private struct OverlayScrollerProbe: NSViewRepresentable {
    final class Probe: NSView {
        private var observing = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            guard !observing, window != nil else { return }
            observing = true
            // Removed by AppKit when the view goes away.
            NotificationCenter.default.addObserver(self, selector: #selector(preferenceChanged),
                                                   name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        }

        /// AppKit sets every scroll view's style after posting this; set ours back once it has.
        @objc private func preferenceChanged() {
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard let scroll = enclosingScrollView, scroll.scrollerStyle != .overlay else { return }
            scroll.scrollerStyle = .overlay
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }
}

extension View {
    /// Put on a ScrollView's content: that scroll view's bars show only while scrolling.
    func overlayScrollers() -> some View { background(OverlayScrollerProbe().allowsHitTesting(false)) }
}
