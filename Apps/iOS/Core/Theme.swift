import SwiftUI

/// Colors, type and metrics live in `Shared/Tokens.swift` (`QI`), aliased as `JC` in
/// `Shared/Palette.swift`; the widgets compile both.
extension JC {
    /// Agent replies are in SF Pro unless Settings switches them to New York, like the Claude apps.
    static let readerSerifKey = "readerSerif"
    static func reading(_ style: Font.TextStyle, serif: Bool) -> Font { .system(style, design: serif ? .serif : .default) }
    /// Reader prose at the token size (`QI.Typo.readerBody`), scaled by Dynamic Type.
    static func reading(serif: Bool) -> Font { QI.Typo.readerBody(serif: serif) }
}

extension Color {
    /// "#RRGGBB" or "RRGGBB" from data (project and harness colors). Falls back to `textMuted`.
    init(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard s.count == 6, let v = UInt32(s, radix: 16) else { self = QI.textMuted; return }
        self.init(uiColor: QI.srgb(v))
    }
}

/// Section label used instead of boxed headers: `QI.Typo.section`, uppercase as a style (the string
/// stays in sentence case).
struct SectionLabel: View {
    var text: String
    var color: Color = QI.textMuted
    init(_ text: String, color: Color = QI.textMuted) { self.text = text; self.color = color }
    var body: some View {
        Text(text)
            .font(QI.Typo.section)
            .foregroundStyle(color)
            .textCase(.uppercase)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The filled button: `accent` by default, `attention` with `onAttention` when it answers a waiting agent.
struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = QI.accent
    var foreground: Color = QI.onAccent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(QI.Typo.button)
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: QI.Metric.buttonHeight)
            .background(tint, in: RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

extension PrimaryButtonStyle {
    /// The main answer on a card: high contrast and no color, so color stays with the status dots.
    static var answer: PrimaryButtonStyle { PrimaryButtonStyle(tint: QI.text, foreground: QI.bg) }
}

/// The answer that can't be undone, next to a main Deny.
struct DangerOutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous)
        configuration.label
            .font(QI.Typo.button)
            .foregroundStyle(QI.errorText)
            .frame(maxWidth: .infinity, minHeight: QI.Metric.buttonHeight)
            .overlay(shape.strokeBorder(QI.error, lineWidth: 1))
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// A quiet filled button for the choice next to a primary one (Deny next to Allow).
struct NeutralButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(QI.Typo.button)
            .foregroundStyle(QI.text)
            .frame(maxWidth: .infinity, minHeight: QI.Metric.buttonHeight)
            .background(QI.control, in: RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(QI.Typo.row)
            .foregroundStyle(QI.text)
            .frame(maxWidth: .infinity, minHeight: QI.Metric.buttonHeight, alignment: .leading)
            .padding(.horizontal, QI.Metric.space4)
            .background(QI.control, in: RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

extension View {
    /// Plain list look: full-width transparent rows with hairline separators on `QI.bg`.
    func hairlineList() -> some View {
        self.listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(QI.bg)
    }
    func hairlineRow() -> some View {
        self.listRowBackground(Color.clear)
            .listRowSeparatorTint(QI.separator)
            .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20))
    }
}

extension View {
    /// Screen title for the tab roots: compact, left-aligned in the top bar row, regular SF Pro
    /// semibold. Replaces the large title, which spent a tall band of space above every screen.
    func screenTitle(_ title: String) -> some View {
        navigationTitle(title)
            .toolbarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(title)
                        .font(.system(size: 22, weight: .semibold))
                        .tracking(-0.3)
                        .foregroundStyle(QI.text)
                        .fixedSize()
                        .accessibilityAddTraits(.isHeader)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .contentMargins(.top, 4, for: .scrollContent)
            .listSectionSpacing(.compact)
    }
}
