import SwiftUI
import JoinerProtocol

/// Harness marks drawn with SwiftUI shapes (no SVG decoding on device). Antigravity's gradient arch is
/// the one bitmap, shared with the Mac app.
struct HarnessLogo: View {
    static let antigravity = UIImage(data: HarnessArtwork.antigravityPNG)

    var harnessID: String
    var glyph: String = "terminal"
    var size: CGFloat = 26
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    var body: some View {
        let s = size * min(scale, 1.6)
        Group {
            switch harnessID {
            case "claude":
                ClaudeStar().fill(JC.claude)
            case "opencode", "opencode2":
                OpenCodeRing().fill(JC.text, style: FillStyle(eoFill: true))
            case "agy":
                if let image = Self.antigravity { Image(uiImage: image).resizable().interpolation(.high).scaledToFit() }
            case "pi":
                Text("\u{03C0}").font(.system(size: s * 1.05, weight: .semibold, design: .serif)).foregroundStyle(JC.text)
            default:
                Image(systemName: UIImage(systemName: glyph) == nil ? "terminal" : glyph)
                    .resizable().scaledToFit().padding(s * 0.12).foregroundStyle(JC.text)
            }
        }
        .frame(width: s, height: s)
        .accessibilityHidden(true)
    }
}

/// Twelve rounded spokes, alternating long and short (24 unit grid).
struct ClaudeStar: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let k = min(rect.width, rect.height) / 24
        for i in 0..<12 {
            let length: CGFloat = i % 2 == 0 ? 7 : 10
            let spoke = Path(roundedRect: CGRect(x: 11, y: 1, width: 2, height: length), cornerRadius: 1)
            let t = CGAffineTransform(translationX: 12, y: 12)
                .rotated(by: CGFloat(i) * .pi / 6)
                .translatedBy(x: -12, y: -12)
            path.addPath(spoke.applying(t))
        }
        return path.applying(CGAffineTransform(scaleX: k, y: k).translatedBy(x: 0, y: 0))
            .applying(CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}

struct OpenCodeRing: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / 24
        var p = Path()
        p.addRect(CGRect(x: 2, y: 0, width: 20, height: 24))
        p.addRect(CGRect(x: 7, y: 4.8, width: 10, height: 14.4))
        return p.applying(CGAffineTransform(scaleX: k, y: k)).applying(CGAffineTransform(translationX: rect.minX, y: rect.minY))
    }
}
