import SwiftUI
import AppKit
import JoinerProtocol

extension Color {
    /// "#RRGGBB" or "RRGGBB". Falls back to gray on bad input.
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        guard s.count == 6, Scanner(string: s).scanHexInt64(&v) else {
            self = Color(white: 0.5); return
        }
        self.init(.sRGB, red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255, opacity: 1)
    }
}

/// The app's original token names, kept so the views that use them restyle without edits. Every
/// color here is an alias of a Quiet Inbox token (`Tokens.swift`), except the Claude brand colors and
/// the terminal's own colors.
enum JC {
    static let amber = QI.attention
    static let amberText = QI.attentionText
    static let amberCode = QI.attentionText
    static let amberInk = QI.onAttention
    static let blue = QI.accent
    static let blueText = QI.accent
    static let green = QI.done
    static let greenText = QI.done
    static let red = QI.error
    static let redText = QI.errorText
    /// Brand colors, used at glyph size.
    static let claude = Color(hex: "#D97757")
    static let claudeText = Color(hex: "#F5B9A3")
    static let idle = QI.textMuted
    /// The terminal's own colors.
    static let termText = Color(hex: "#E5E5EA")
    static let termDim = Color(hex: "#8E8E93")
    static let secondary = QI.textMuted
    static let secondaryStrong = QI.textMuted
    /// A primary button's fill and the ink on it.
    static let primaryFill = QI.accent
    static let primaryInk = QI.onAccent
    /// Ink on a blue fill.
    static let blueInk = QI.onAccent

    /// Fills by role. Pick one of these, not a new opacity.
    enum Fill {
        /// A row or control under the pointer.
        static let hover = QI.hover
        /// The chosen row, tab or segment.
        static let selected = QI.selection
        /// A control's resting fill (a field, a quiet button).
        static let control = QI.control
        /// A card or inset panel.
        static let card = QI.panel
        /// Hairlines and borders.
        static let hairline = QI.separator
        /// A well sunk into a card: a command to approve, code inside a notice.
        static let inset = QI.inset
        /// Skeleton placeholders while a list loads.
        static let skeleton = QI.hover
    }

    /// How wide content may grow. Nothing the person reads runs edge to edge in a wide window: text,
    /// cards, notices and banners stop at `reading`; pages with a grid or a side rail stop at `page`.
    /// Like every metric below, these follow the ⌘+/⌘− zoom, so a zoomed page keeps its proportions
    /// (the reading column holds about the same number of words per line at any size).
    enum Width {
        /// Every card or notice (attention cards, banners, settings rows) and read-only transcripts.
        @MainActor static var reading: CGFloat { JC.z(760, round: 1) }
        /// A page with a side rail or a grid (Usage), centered past this.
        @MainActor static var page: CGFloat { JC.z(1060, round: 1) }
        /// The most one card in a grid may take (proposals).
        @MainActor static var tile: CGFloat { JC.z(340, round: 1) }
    }

    /// The spacing scale. Paddings and stack spacings pick one of these.
    enum Space {
        @MainActor static var xs: CGFloat { JC.z(4) }
        @MainActor static var s: CGFloat { JC.z(8) }
        @MainActor static var m: CGFloat { JC.z(12) }
        @MainActor static var l: CGFloat { JC.z(16) }
        @MainActor static var xl: CGFloat { JC.z(24) }
        @MainActor static var xxl: CGFloat { JC.z(32) }
    }

    /// A solid backing for a notice drawn over the page (its tint is a wash).
    static let surface = QI.bg
    /// Buttons inside cards, notices and rows.
    @MainActor static var controlHeight: CGFloat { z(28) }

    /// Inside a card or notice.
    @MainActor static var cardPadding: EdgeInsets { EdgeInsets(top: z(12), leading: z(16), bottom: z(12), trailing: z(14)) }

    /// A layout figure (padding, spacing, a fixed frame) at the current zoom, rounded to `round` points
    /// (half points by default) so edges stay on the pixel grid. Reading it inside `body` re-renders
    /// the view when the zoom changes, like `JC.ui` does.
    @MainActor static func z(_ points: CGFloat, round: CGFloat = 0.5) -> CGFloat {
        z(points, factor: UIScale.shared.factor, round: round)
    }

    nonisolated static func z(_ points: CGFloat, factor f: CGFloat, round: CGFloat = 0.5) -> CGFloat {
        f == 1 ? points : (points * f / round).rounded() * round
    }

    /// Text and glyph sizes, before the ⌘+/⌘− zoom (`JC.ui` applies it). Every size in the app is one
    /// of these; the half-point steps are deliberate (metadata at 11.5, controls at 12.5).
    enum Size {
        /// Menu indicators and other tiny glyphs.
        static let glyphSmall: CGFloat = 8
        /// Disclosure chevrons, small marks.
        static let micro: CGFloat = 9
        /// Badges and counts.
        static let tiny: CGFloat = 10
        /// Small print under a control, chip text.
        static let footnote: CGFloat = 10.5
        static let caption: CGFloat = 11
        /// Metadata beside a label: counts, times, secondary lines.
        static let label: CGFloat = 11.5
        static let small: CGFloat = 12
        /// Controls, step rows and dense body text.
        static let bodySmall: CGFloat = 12.5
        static let body: CGFloat = 13
        /// Sidebar project names and other row titles.
        static let bodyLarge: CGFloat = 13.5
        static let large: CGFloat = 14
        /// Markdown body text (instruction files, transcripts, release notes).
        static let reading: CGFloat = QI.Typo.Size.readerBody
        /// Panel headings (Board, Context) and the project name in the header.
        static let heading: CGFloat = 15
        static let subheading: CGFloat = 16
        /// Sheet titles.
        static let sheetTitle: CGFloat = 17
        /// Banner icons.
        static let iconLarge: CGFloat = 18
        static let title: CGFloat = 20
        /// Large numbers (context percent, onboarding headline).
        static let numeral: CGFloat = 22
        /// Big empty-state icons and stat values.
        static let display: CGFloat = 24
    }

    /// Corner radii. Use the nearest step.
    enum Radius {
        @MainActor static var chip: CGFloat { JC.z(6) }
        @MainActor static var row: CGFloat { JC.z(QI.Metric.radiusRow) }
        @MainActor static var card: CGFloat { JC.z(QI.Metric.radiusCard) }
        @MainActor static var composer: CGFloat { JC.z(QI.Metric.radiusComposer) }
        @MainActor static var overlay: CGFloat { JC.z(QI.Metric.radiusSheet) }
    }

    // Every UI font goes through these, so ⌘+ and ⌘− scale the whole app.
    @MainActor static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * UIScale.shared.factor, weight: weight, design: .monospaced)
    }
    @MainActor static func ui(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size * UIScale.shared.factor, weight: weight)
    }
}

extension JC {
    /// Coordinator glyph, tab underline, idea cards. Identity, not status.
    static let coordinatorTint = QI.coordinator
    static let coordinatorText = QI.coordinator
    /// Ink on a coordinator fill.
    static let coordinatorInk = QI.onAccent
    /// Agents waiting on the Mac's resources.
    static let purple = QI.coordinator
    static let orange = QI.attention
}

extension View {
    /// A page's title (Inbox, a Settings page, an instruction file, the store listing).
    @MainActor func pageTitle() -> some View {
        font(JC.ui(JC.Size.title, weight: .semibold)).tracking(-0.3)
    }

    /// The one card style: a quiet fill and a hairline, or with `tint` a wash of that color and a
    /// border in it (amber asks, red errors, blue tips). Padding is the caller's.
    func jcCard(_ tint: Color? = nil, radius: CGFloat = JC.Radius.card) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(shape.fill(tint.map { $0.opacity(0.09) } ?? JC.Fill.card))
            .overlay(shape.strokeBorder(tint.map { $0.opacity(0.30) } ?? JC.Fill.hairline, lineWidth: 1))
    }

    /// Caps content at `width` and places it in the space offered (leading by default), so a card or
    /// notice never stretches across a wide window.
    func readingWidth(_ width: CGFloat = JC.Width.reading, alignment: Alignment = .leading) -> some View {
        frame(maxWidth: width, alignment: alignment).frame(maxWidth: .infinity, alignment: alignment)
    }
}

/// The one notice style, for banners over a page and asks above a terminal: an icon, a line (and an
/// optional second line), then the actions, in a tinted card no wider than the reading column.
struct JCNotice<Actions: View>: View {
    let icon: String
    let tint: Color
    let title: Text
    var detail: String?
    var mono = false
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: JC.Space.m) {
            Image(systemName: icon).font(JC.ui(JC.Size.large, weight: .medium)).foregroundStyle(tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                title.font(JC.ui(JC.Size.body)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty {
                    Text(detail).font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondaryStrong).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) { actions() }.fixedSize()
        }
        .padding(JC.cardPadding)
        .jcCard(tint)
    }
}

extension SessionState {
    var color: Color {
        switch self {
        // Color means "needs you" or "failed"; working and starting carry the accent (the spinner).
        // Everything else is quiet.
        case .needsInput: QI.attention
        case .error: QI.error
        case .working, .starting: QI.accent
        case .done, .ready, .rateLimited, .waitingForResources, .parked, .exited: QI.textMuted
        }
    }

    var label: String {
        switch self {
        case .starting: "starting"
        case .ready: "ready"
        case .working: "working"
        case .needsInput: "needs you"
        case .waitingForResources: "waiting"
        case .done: "done"
        case .error: "error"
        case .rateLimited: "limit"
        case .parked: "parked"
        case .exited: "exited"
        }
    }

    /// Counts as a live agent in sidebar totals.
    var isActive: Bool {
        switch self {
        case .done, .exited, .parked: false
        default: true
        }
    }
}

extension ProjectKind {
    var label: String {
        switch self {
        case .ios: "iOS"
        case .android: "Android"
        case .iosAndAndroid: "iOS + Android"
        case .web: "Website"
        case .mac: "macOS app"
        case .mixed: "Web app + iOS"
        case .other: "Project"
        }
    }
}

/// Registry manifests give an SF Symbol name ("sparkle"); older data gives a single letter.
struct HarnessGlyph: View {
    let glyph: String
    var size: CGFloat = 11
    var body: some View {
        if glyph.count > 1, glyph.allSatisfy({ $0.isASCII }) {
            Image(systemName: glyph).font(JC.ui(size, weight: .bold))
        } else {
            Text(glyph).font(JC.ui(size, weight: .bold))
        }
    }
}

extension HarnessInfo {
    /// Short label used in tab captions: "Claude", "Antigravity", "OpenCode Go".
    var shortName: String { id == "claude" ? "Claude" : displayName }
}

extension Date {
    /// "12m", "3h", "2 days".
    var compactAge: String {
        let s = max(0, Int(Date.now.timeIntervalSince(self)))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        let d = s / 86400
        return d == 1 ? "1 day" : "\(d) days"
    }
}

func formattedGB(_ bytes: UInt64) -> String {
    String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
}

func abbreviatedPath(_ p: String) -> String { (p as NSString).abbreviatingWithTildeInPath }

/// App-wide zoom (⌘+, ⌘−, ⌘0), like Safari's or Xcode's: text and the layout around it (spacing,
/// radii, column widths) grow together. Views read `factor` through `JC.ui`, `JC.mono`, `JC.z` and
/// the `JC` layout tokens, so one change re-renders them once; the terminal font follows the same
/// factor. Remembered across launches.
@MainActor @Observable
final class UIScale {
    static let shared = UIScale()
    nonisolated static let key = "uiScale"
    /// Discrete steps, small enough that one press never reflows a page by surprise.
    nonisolated static let steps: [CGFloat] = [0.85, 0.92, 1, 1.1, 1.2, 1.3, 1.45, 1.6]

    enum Step: Sendable { case `in`, out, reset }

    private(set) var factor: CGFloat
    /// Counts the changes the person made (not the restore at launch), so the size HUD shows once per press.
    private(set) var changes = 0
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        factor = Self.restored(defaults.object(forKey: Self.key))
    }

    var canZoomIn: Bool { factor < (Self.steps.last ?? 1) - 0.001 }
    var canZoomOut: Bool { factor > (Self.steps.first ?? 1) + 0.001 }
    var isActualSize: Bool { factor == 1 }
    /// "125%".
    var percent: String { Self.percent(factor) }

    /// Applies a step; false when already at that limit (nothing changed).
    @discardableResult
    func apply(_ step: Step) -> Bool {
        let next = Self.next(step, from: factor)
        changes += 1
        guard next != factor else { return false }
        factor = next
        if next == 1 { defaults.removeObject(forKey: Self.key) } else { defaults.set(Double(next), forKey: Self.key) }
        return true
    }

    /// Shows a size without saving it or counting a press (snapshot tests).
    func preview(_ f: CGFloat) { factor = Self.restored(Double(f)) }

    // MARK: Step logic (pure)

    nonisolated static func next(_ step: Step, from f: CGFloat) -> CGFloat {
        switch step {
        case .in: steps.first { $0 > f + 0.001 } ?? f
        case .out: steps.last { $0 < f - 0.001 } ?? f
        case .reset: 1
        }
    }

    /// The saved value, snapped to the nearest step; anything missing or unreadable is 1.
    nonisolated static func restored(_ saved: Any?) -> CGFloat {
        let value: Double? = switch saved {
        case let d as Double: d
        case let n as NSNumber: n.doubleValue
        case let s as String: Double(s)
        default: nil
        }
        guard let value, value.isFinite, value > 0 else { return 1 }
        return steps.min { abs($0 - value) < abs($1 - value) } ?? 1
    }

    nonisolated static func percent(_ f: CGFloat) -> String { "\(Int((f * 100).rounded()))%" }
}
