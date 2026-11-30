import SwiftUI
import AppKit
import QuartzCore

/// Behind-window blur with an adjustable radius, built on the private `CABackdropLayer` and
/// `CAFilter` (what NSVisualEffectView uses internally). Looked up at runtime, and every private key
/// is checked before it's set (`responds(to:)` for the layer's setter, the filter's own `inputKeys`
/// for its inputs): KVC on a key that doesn't exist raises an exception Swift can't catch. If a future
/// macOS drops any of them, `isAvailable` is false and the caller uses the system blur instead.
struct BackdropFilterView: NSViewRepresentable {
    /// Gaussian radius in points, 0...200.
    var radius: Double
    /// 1 is unchanged; 0 is gray; above 1 boosts color.
    var saturation: Double

    static var isAvailable: Bool { BackdropFilterNSView.isAvailable }

    func makeNSView(context: Context) -> BackdropFilterNSView { BackdropFilterNSView() }
    func updateNSView(_ v: BackdropFilterNSView, context: Context) {
        v.configure(radius: radius, saturation: saturation)
    }
}

final class BackdropFilterNSView: NSView {
    static let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type
    static let filterClass = NSClassFromString("CAFilter") as? NSObject.Type
    private static let windowServerAwareSetter = NSSelectorFromString("setWindowServerAware:")

    /// Both classes exist, the backdrop layer takes `windowServerAware`, and a Gaussian filter takes
    /// `inputRadius`. Checked once.
    static let isAvailable: Bool = {
        guard let cls = backdropClass, filterClass != nil,
              cls.instancesRespond(to: windowServerAwareSetter),
              let blur = filter("gaussianBlur") else { return false }
        return inputKeys(of: blur).contains("inputRadius")
    }()

    private var backdrop: CALayer?
    private var applied: (Double, Double)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        guard Self.isAvailable, let cls = Self.backdropClass else { return }
        let b = cls.init()
        guard b.responds(to: Self.windowServerAwareSetter) else { return }
        b.setValue(true, forKey: "windowServerAware")   // sample the desktop and other windows
        b.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        b.frame = bounds
        layer?.addSublayer(b)
        backdrop = b
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdrop?.frame = bounds
        CATransaction.commit()
    }

    func configure(radius: Double, saturation: Double) {
        guard let b = backdrop, applied.map({ $0 != (radius, saturation) }) ?? true else { return }
        applied = (radius, saturation)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        var filters: [NSObject] = []
        if radius > 0, let f = Self.filter("gaussianBlur") {
            let keys = Self.inputKeys(of: f)
            if keys.contains("inputRadius") {
                f.setValue(radius, forKey: "inputRadius")
                if keys.contains("inputNormalizeEdges") { f.setValue(true, forKey: "inputNormalizeEdges") }
                filters.append(f)
            }
        }
        if abs(saturation - 1) > 0.01, let f = Self.filter("colorSaturate"), Self.inputKeys(of: f).contains("inputAmount") {
            f.setValue(saturation, forKey: "inputAmount")
            filters.append(f)
        }
        b.filters = filters
    }

    /// The input keys a filter declares; empty when it can't say.
    private static func inputKeys(of f: NSObject) -> Set<String> {
        let sel = NSSelectorFromString("inputKeys")
        guard f.responds(to: sel), let keys = f.perform(sel)?.takeUnretainedValue() as? [String] else { return [] }
        return Set(keys)
    }

    private static func filter(_ type: String) -> NSObject? {
        guard let cls = filterClass else { return nil }
        let sel = NSSelectorFromString("filterWithType:")
        guard cls.responds(to: sel) else { return nil }
        return cls.perform(sel, with: type)?.takeUnretainedValue() as? NSObject
    }
}
