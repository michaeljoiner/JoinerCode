import SwiftUI
import AppKit

/// Which part of the UI a glass surface belongs to. Each role maps intensity to a different
/// mix of solid fill, tint and real glass.
public enum GlassRole: Sendable {
    case window     // the whole window backdrop (behind-window blur of the desktop)
    case content    // the large main pane
    case card       // cards, device panels
    case pill       // small controls
    case overlay    // launcher, popovers
}

/// Global glass setting, 0...1. 0 is a solid dark UI (best legibility, no blur); 1 is maximum
/// clear glass (desktop shows through).
public enum GlassSettings {
    public static let key = "glassIntensity"
    public static let defaultValue = 0.7

    public static func clamp(_ v: Double) -> Double { min(1, max(0, v)) }

    /// Background alpha for the terminal so it follows the glass setting.
    /// AppModel applies it to `TerminalTheme` at launch and whenever the slider moves.
    /// The window glass already carries the darkness, so the terminal adds only a light shade that
    /// fades on the same straight line as everything else.
    public static func terminalAlpha(for intensity: Double) -> Double {
        let t = clamp(intensity)
        return 0.3 * (1 - t)
    }
}

struct GlassParams {
    enum Kind { case none, identity, regular, clear }
    var base: Color
    var baseAlpha: Double
    var lift: Double      // white wash on top of the fill, grows with intensity for small controls
    var stroke: Double
    var kind: Kind

    init(role: GlassRole, intensity: Double) {
        let t = GlassSettings.clamp(intensity)
        func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255, opacity: 1) }
        switch role {
        case .window:
            base = rgb(30, 32, 44); baseAlpha = 0; lift = 0; stroke = 0.10; kind = .none
        case .content:
            // A fixed shade over the window glass: the main pane clears at exactly the sidebar's
            // rate and stays a touch darker for reading.
            base = rgb(10, 11, 16); baseAlpha = 0.1; lift = 0; stroke = 0; kind = .none
        case .card:
            // Glass belongs on controls and toolbars, not on content: a card stays a solid fill at
            // every setting, a little more opaque than a control so text on it reads.
            base = rgb(38, 40, 50); baseAlpha = max(0.4, (1 - t) * 0.95); lift = 0.03 * t; stroke = 0.09
            kind = .identity
        case .pill:
            base = rgb(38, 40, 50); baseAlpha = (1 - t) * 0.95; lift = 0.045 * t; stroke = 0.09 + 0.02 * t
            kind = t < 0.04 ? .identity : .regular
        case .overlay:
            base = rgb(32, 34, 46); baseAlpha = 1 - 0.5 * t; lift = 0; stroke = 0.14
            kind = t < 0.04 ? .identity : .regular
        }
    }
}

private struct GlassEffectIf<S: Shape>: ViewModifier {
    let kind: GlassParams.Kind
    let shape: S
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        switch kind {
        case .none, .identity:
            content
        case .regular:
            content.glassEffect(style(.regular), in: shape)
        case .clear:
            content.glassEffect(style(.clear), in: shape)
        }
    }

    private func style(_ g: Glass) -> Glass {
        var g = g
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive() }
        return g
    }
}

private struct GlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let role: GlassRole
    let shape: S
    let tint: Color?
    let interactive: Bool
    @AppStorage(GlassSettings.key) private var intensity = GlassSettings.defaultValue

    func body(content: Content) -> some View {
        let p = GlassParams(role: role, intensity: intensity)
        if role == .window {
            content.background { WindowGlassBackground() }
        } else {
            content
                .background {
                    ZStack {
                        shape.fill(p.base.opacity(p.baseAlpha))
                        if p.lift > 0 { shape.fill(Color.white.opacity(p.lift)) }
                    }
                }
                .modifier(GlassEffectIf(kind: p.kind, shape: shape, tint: tint, interactive: interactive))
                .overlay { if p.stroke > 0 { shape.strokeBorder(Color.white.opacity(p.stroke), lineWidth: 1) } }
        }
    }
}

extension View {
    /// The one glass look. Every glass element in the app goes through this so the intensity
    /// slider changes all of them together.
    func glassSurface<S: InsettableShape>(_ role: GlassRole = .card, in shape: S, tint: Color? = nil,
                                          interactive: Bool = false) -> some View {
        modifier(GlassSurfaceModifier(role: role, shape: shape, tint: tint, interactive: interactive))
    }

    func glassSurface(_ role: GlassRole = .card, cornerRadius: CGFloat, tint: Color? = nil,
                      interactive: Bool = false) -> some View {
        glassSurface(role, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                     tint: tint, interactive: interactive)
    }
}

/// The window backdrop: what's behind the window run through a Gaussian blur (radius 7 at Clear,
/// so text is unreadable but lines and shapes stay visible), desaturated, under a dark tint and
/// shade. The slider moves only the shade and blur, on one straight line for every pane: Solid is
/// an opaque dark fill; Clear is the hand-tuned look (tint 0.32, shade 0.64, color 0.22, light 0.27).
/// Without the private backdrop filter it falls back to the system's dark HUD blur.
struct WindowGlassBackground: View {
    @AppStorage(GlassSettings.key) private var intensity = GlassSettings.defaultValue

    var body: some View {
        let t = GlassSettings.clamp(intensity)
        ZStack {
            if BackdropFilterView.isAvailable {
                BackdropFilterView(radius: Self.blurRadius(t), saturation: 0.22)
            } else {
                BehindWindowBlur(material: .hudWindow)
            }
            Rectangle().fill(Self.ink.opacity(0.32))
            Rectangle().fill(Self.ink.opacity(Self.shadeAlpha(t)))
            SpecularSheen(strength: 0.15 + 0.12 * t)
        }
        .ignoresSafeArea()
    }

    private static let ink = Color(.sRGB, red: 8 / 255, green: 9 / 255, blue: 14 / 255, opacity: 1)

    /// 1 (opaque) at Solid down to 0.64 at Clear.
    static func shadeAlpha(_ t: Double) -> Double { 1 - 0.36 * t }

    /// Softer toward Solid, where little shows through anyway; 7 points at Clear.
    static func blurRadius(_ t: Double) -> Double { 7 + 23 * (1 - t) }
}

/// The system's behind-window blur in its dark HUD material. Lighter materials (`.sidebar`,
/// `.fullScreenUI`) add a gray haze that reads washed out over dark content.
struct BehindWindowBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = NSAppearance(named: .darkAqua)
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Light catching the glass: a soft wash from the top edge and a brighter rim on the top-left,
/// fading out toward the bottom-right, the way a pane lit from above reads.
struct SpecularSheen: View {
    var strength: Double

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.white.opacity(0.07 * strength), .clear],
                           startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.22))
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.32 * strength),
                                                      Color.white.opacity(0.06 * strength),
                                                      Color.white.opacity(0.14 * strength)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing),
                              lineWidth: 1)
        }
        .allowsHitTesting(false)
    }
}

// MARK: Shared controls

/// Capsule control on the pill glass. `selected` adds the blue tint used for open panels.
struct PillButtonStyle: ButtonStyle {
    var selected = false
    var tint: Color = JC.blue
    var height: CGFloat = 36
    var horizontal: CGFloat = 14

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(JC.ui(JC.Size.bodySmall))
            .padding(.horizontal, horizontal)
            .frame(height: height)
            .background { if selected { Capsule().fill(tint.opacity(0.16)) } }
            .glassSurface(.pill, in: Capsule())
            .overlay { if selected { Capsule().strokeBorder(tint.opacity(0.55), lineWidth: 1) } }
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// Rounded-rect small button (Home / Rotate / Allow...).
struct RectButtonStyle: ButtonStyle {
    /// The hierarchy, loudest first: `filled` (one per card: the answer the ask wants), `outline` (the
    /// other choices), `plain` (glass, for toolbars), `quiet` (text only: Dismiss, Not now, Later).
    enum Kind { case plain, filled(Color, Color), outline, quiet }
    var kind: Kind = .plain
    /// At 100%; the button grows with the ⌘+/⌘− zoom like its label.
    var height: CGFloat = 32
    var radius: CGFloat = JC.Radius.row

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let label = configuration.label
            .font(JC.ui(JC.Size.bodySmall, weight: { if case .filled = kind { return .semibold } else { return .regular } }()))
            .padding(.horizontal, JC.z(14))
            .frame(height: JC.z(height))
        Group {
            switch kind {
            case .plain:
                label.glassSurface(.pill, in: shape)
            case .filled(let bg, let fg):
                label.foregroundStyle(fg).background(shape.fill(bg))
            case .outline:
                label.overlay { shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 1) }
            case .quiet:
                label.foregroundStyle(JC.secondaryStrong).padding(.horizontal, -6)
            }
        }
        .opacity(configuration.isPressed ? 0.7 : 1)
        .contentShape(shape)
    }
}

struct Dot: View {
    var color: Color
    var size: CGFloat = 7
    var body: some View { Circle().fill(color).frame(width: size, height: size) }
}

struct ProjectTile: View {
    let name: String
    let colorHex: String
    var size: CGFloat = 34
    var radius: CGFloat = 10
    /// The project folder: when it has an app icon, that icon is the tile.
    var rootPath: String?

    var body: some View {
        if let rootPath, let icon = ProjectIcons.shared.image(for: rootPath) {
            Image(nsImage: icon).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            letter
        }
    }

    private var letter: some View {
        Text(String(name.first ?? "?").uppercased())
            .font(JC.ui(size * 0.38, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color(hex: colorHex)))
    }
}

struct SectionLabel: View {
    let text: String
    var color: Color = JC.secondary
    init(_ text: String, color: Color = JC.secondary) { self.text = text; self.color = color }
    var body: some View {
        Text(text.uppercased())
            .font(JC.ui(JC.Size.caption, weight: .semibold))
            .tracking(0.66)
            .foregroundStyle(color)
    }
}
