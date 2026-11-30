import SwiftUI

/// Colours live in `Shared/Palette.swift`, which the widgets compile too.
extension JC {
    /// Agent replies are in SF Pro unless Settings switches them to New York, like the Claude apps.
    static let readerSerifKey = "readerSerif"
    static func reading(_ style: Font.TextStyle, serif: Bool) -> Font { .system(style, design: serif ? .serif : .default) }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        if s.count != 6 { s = "808080" }
        let v = UInt32(s, radix: 16) ?? 0x808080
        self.init(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255)
    }
}

/// Section label used instead of boxed headers.
struct SectionLabel: View {
    var text: String
    var color: Color = JC.text2
    init(_ text: String, color: Color = JC.text2) { self.text = text; self.color = color }
    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = JC.accent
    var foreground: Color = JC.onAccent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(tint, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// A quiet filled button for the choice next to a primary one (Deny next to Allow).
struct NeutralButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(JC.text)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(JC.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body)
            .foregroundStyle(JC.text)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .padding(.horizontal, 16)
            .background(JC.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

extension View {
    /// Plain list look: transparent rows with hairline separators on the near-black background.
    func hairlineList() -> some View {
        self.listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(JC.bg)
    }
    func hairlineRow() -> some View {
        self.listRowBackground(Color.clear)
            .listRowSeparatorTint(JC.line)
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
                        .foregroundStyle(JC.text)
                        .fixedSize()
                        .accessibilityAddTraits(.isHeader)
                }
                .sharedBackgroundVisibility(.hidden)
            }
            .contentMargins(.top, 4, for: .scrollContent)
            .listSectionSpacing(.compact)
    }
}
