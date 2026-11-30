import SwiftUI

/// One segment of a `JCSegmented`: a title, an icon (name in the tooltip), or both.
struct JCSegment<T: Hashable> {
    let value: T
    var title: String? = nil
    var symbol: String? = nil
    var help: String? = nil
}

/// The app's one segmented control: a faint track with a lighter thumb on the chosen segment.
/// Selection shows as fill and brightness; the weight never changes, so labels don't shift.
struct JCSegmented<T: Hashable>: View {
    let items: [JCSegment<T>]
    /// nil: no segment is chosen (a custom value set elsewhere).
    let selection: T?
    let onSelect: (T) -> Void
    var height: CGFloat = 26

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.value) { item in
                let on = item.value == selection
                Button { onSelect(item.value) } label: {
                    HStack(spacing: 5) {
                        if let symbol = item.symbol { Image(systemName: symbol).font(JC.ui(JC.Size.small, weight: .medium)) }
                        if let title = item.title { Text(title).font(JC.ui(JC.Size.small, weight: .medium)).lineLimit(1) }
                    }
                    .foregroundStyle(on ? Color.primary : JC.secondaryStrong)
                    .padding(.horizontal, item.title == nil ? 0 : 10)
                    .frame(minWidth: item.title == nil ? 30 : nil)
                    .frame(height: height - 4)
                    .background { if on { RoundedRectangle(cornerRadius: JC.Radius.chip, style: .continuous).fill(Color.white.opacity(0.14)) } }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.help ?? "")
                .accessibilityLabel(item.title ?? item.help ?? "")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).fill(Color.white.opacity(0.06)))
        .fixedSize()
    }
}

/// A bare control with no outline: dim at rest, brighter under the pointer. `active` gives it a
/// tinted fill, for a mode that is on (taking control of a device).
struct QuietButtonStyle: ButtonStyle {
    var tint: Color? = nil
    var active = false
    var activeTint: Color = JC.amber
    var height: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        QuietButtonBody(configuration: configuration, style: self)
    }

    private struct QuietButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let style: QuietButtonStyle
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            let color: Color = style.active ? JC.amberText
                : style.tint ?? Color.primary.opacity(!enabled ? 0.3 : hover || configuration.isPressed ? 0.9 : 0.6)
            configuration.label
                .foregroundStyle(color)
                .frame(minWidth: style.height, minHeight: style.height)
                .background { if style.active { Capsule().fill(style.activeTint.opacity(0.18)) } }
                .contentShape(Rectangle())
                .onHover { hover = $0 }
        }
    }
}

/// Text tabs over `JCSegmented` (Devices platform picker, listing preview groups).
struct StudioTabs<T: Hashable>: View {
    let items: [(value: T, title: String)]
    @Binding var selection: T

    var body: some View {
        JCSegmented(items: items.map { JCSegment(value: $0.value, title: $0.title) }, selection: selection) { selection = $0 }
    }
}

/// Small rounded tag: scope, load mode, glob, token count.
struct StudioChip: View {
    let text: String
    var tint: Color? = nil
    var body: some View {
        Text(text)
            .font(JC.ui(JC.Size.footnote)).lineLimit(1)
            .foregroundStyle(tint ?? JC.secondaryStrong)
            .padding(.horizontal, 7).frame(height: 18)
            .background(Capsule().fill((tint ?? Color.white).opacity(tint == nil ? 0.08 : 0.14)))
    }
}

/// Small action button used across the studio screens. Any `filled` makes it the white primary.
struct StudioButton: View {
    let title: String
    var filled: Color? = nil
    var action: () -> Void
    var body: some View {
        Button(action: action) { Text(title) }
            .buttonStyle(RectButtonStyle(kind: filled == nil ? .plain : .primary, height: 28, radius: JC.Radius.row))
    }
}

/// Card with the standard surface and padding.
struct StudioCard<Content: View>: View {
    var tint: Color? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassSurface(.card, cornerRadius: JC.Radius.card, tint: tint)
    }
}

extension ToolReply {
    /// Maestro missing or similar setup problem, shown as install help rather than a raw error.
    var isMaestroMissing: Bool { text.contains("Maestro is not installed") }
}

extension RectButtonStyle.Kind {
    /// The primary action: white with dark ink. Amber is kept for answering an agent, blue for links
    /// and selection.
    static var primary: Self { .filled(JC.primaryFill, JC.primaryInk) }
}

/// The small chevron after a menu or popover label ("Opus 5.5 ⌃"): it opens something, it doesn't fold.
struct MenuIndicator: View {
    var symbol = "chevron.down"

    var body: some View {
        Image(systemName: symbol).font(JC.ui(JC.Size.glyphSmall, weight: .semibold)).opacity(0.7)
            .accessibilityHidden(true)
    }
}

/// The one disclosure chevron: points right when folded, down when open. `visible` lets a row show it
/// only on hover.
struct DisclosureChevron: View {
    let open: Bool
    var visible = true

    var body: some View {
        Image(systemName: "chevron.right").font(JC.ui(JC.Size.micro, weight: .semibold))
            .foregroundStyle(JC.secondary)
            .rotationEffect(.degrees(open ? 90 : 0))
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(true)
    }
}

/// The empty state's action: plain text that reads as clickable (brighter than the message), with a
/// faint capsule under the pointer. No border or fill at rest.
private struct EmptyStateActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ActionBody(configuration: configuration) }

    private struct ActionBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hover = false

        var body: some View {
            configuration.label
                .font(JC.ui(JC.Size.bodySmall, weight: .medium))
                .foregroundStyle(Color.primary.opacity(hover || configuration.isPressed ? 1 : 0.85))
                .padding(.horizontal, 10).frame(height: 26)
                .background(Capsule().fill(hover ? JC.Fill.hover : Color.clear))
                .contentShape(Capsule())
                .onHover { hover = $0 }
        }
    }
}

/// The one empty state: a line of quiet text, centred, with an optional quiet action. No icon.
struct EmptyStateView: View {
    let text: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 8) {
            Text(text).font(JC.ui(JC.Size.body)).foregroundStyle(JC.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
            if let actionTitle, let action {
                Button(action: action) { Text(actionTitle) }
                    .buttonStyle(EmptyStateActionStyle())
            }
        }
        .frame(maxWidth: .infinity)
    }
}
