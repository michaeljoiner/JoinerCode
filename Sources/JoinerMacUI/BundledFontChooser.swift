import SwiftUI
import JoinerTerminal

/// Settings › Terminal: the fonts that ship with the app, each name drawn in its own face. Click one
/// to use it; click it again to go back to the style's font.
struct BundledFontRow: View {
    @Bindable var store: TerminalStyleStore

    var body: some View {
        SettingsRow(title: "Included", subtitle: "Fonts that come with JoinerCode") {
            HStack(spacing: JC.z(6)) {
                ForEach(BundledFonts.all) { font in
                    let on = store.choice.fontFamily == font.family
                    Button { store.setFontFamily(on ? nil : font.family) } label: {
                        Text(font.title)
                            .font(.custom(font.family, size: JC.Size.body * UIScale.shared.factor))
                            .foregroundStyle(on ? JC.primaryInk : Color.primary)
                            .padding(.horizontal, JC.z(9))
                            .frame(height: JC.z(26))
                            .background(Capsule().fill(on ? JC.primaryFill : JC.Fill.control))
                    }
                    .buttonStyle(.plain)
                    .help(on ? "Using \(font.title). Click to go back to the style's font." : "Use \(font.title)")
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }
}

/// OLED's "Reader feel": Monaspace Neon with texture healing, the calmest of the included fonts for
/// long reads. Off goes back to the style's font.
struct ReaderFeelRow: View {
    @Bindable var store: TerminalStyleStore

    static let family = BundledFonts.monaspaceNeon.family

    var body: some View {
        SettingsRow(title: "Reader feel", subtitle: "Monaspace Neon with texture healing") {
            Toggle("Reader feel", isOn: Binding(get: { store.choice.fontFamily == Self.family },
                                                set: { store.setFontFamily($0 ? Self.family : nil) }))
                .toggleStyle(.switch).labelsHidden()
        }
    }
}

extension TerminalFonts {
    /// The font menu's list without the included fonts, which have their own row.
    @MainActor static func installedOnly(_ families: [String]) -> [String] {
        let bundled = Set(BundledFonts.all.map(\.family))
        return families.filter { !bundled.contains($0) }
    }
}
