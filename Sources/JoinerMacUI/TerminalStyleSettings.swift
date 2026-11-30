import SwiftUI
import JoinerTerminal

/// Settings › General › Terminal: the style, the font and its size, with a small preview drawn in
/// the style's own colors. Every change applies to all terminals at once.
struct TerminalStyleSettingsCard: View {
    @Bindable private var store = TerminalStyleStore.shared
    @State private var families: [String] = []
    /// New and resumed Claude Code agents show their newest picture in a pane beside the conversation.
    @AppStorage(ClaudeLookSync.imagePaneKey) private var imagePane = true

    var body: some View {
        let style = store.style
        SettingsCard("Terminal", footer: "\(style.preset.summary) Text size above also zooms the terminals. ⌘F finds, ⇧⌘E labels the links and paths on screen, ⌘↑ and ⌘↓ jump between turns.") {
            SettingsRow(title: "Style") {
                Picker("Style", selection: Binding(get: { store.choice.preset }, set: { store.select($0) })) {
                    ForEach(TerminalStyle.Preset.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            SettingsRow(title: "Font") {
                Picker("Font", selection: Binding(get: { store.choice.fontFamily ?? "" },
                                                  set: { store.setFontFamily($0.isEmpty ? nil : $0) })) {
                    Text("SF Mono").tag("")
                    Divider()
                    ForEach(BundledFonts.all) { Text($0.title).tag($0.family) }
                    Divider()
                    ForEach(families, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().fixedSize()
            }
            BundledFontRow(store: store)
            if style.preset == .oled { ReaderFeelRow(store: store) }
            SettingsRow(title: "Show images beside the agent", subtitle: "For Claude Code agents started or resumed after a change") {
                Toggle("Show images beside the agent", isOn: $imagePane).toggleStyle(.switch).labelsHidden()
            }
            SettingsRow(title: "Size") {
                HStack(spacing: 6) {
                    SettingsIconButton(symbol: "minus", help: "Smaller") { store.setFontSize(style.fontSize - 1) }
                        .disabled(style.fontSize <= TerminalStyleChoice.sizeRange.lowerBound)
                    Text("\(Int(style.fontSize)) pt")
                        .font(JC.mono(JC.Size.bodySmall)).monospacedDigit().frame(minWidth: JC.z(48))
                    SettingsIconButton(symbol: "plus", help: "Larger") { store.setFontSize(style.fontSize + 1) }
                        .disabled(style.fontSize >= TerminalStyleChoice.sizeRange.upperBound)
                    Button("Default") { store.setFontSize(nil) }.settingsButton().disabled(store.choice.fontSize == nil)
                }
            }
            TerminalStylePreview(style: style)
        }
        .task {
            // The font list is built once and kept; the menu shows SF Mono until it's ready.
            if families.isEmpty { families = TerminalFonts.installedOnly(TerminalFonts.monospacedFamilies) }
        }
    }
}

/// A few lines in the style's palette, font and spacing: what an agent's terminal will look like.
struct TerminalStylePreview: View {
    let style: TerminalStyle
    @Environment(\.colorScheme) private var scheme

    /// One line of colored runs.
    private func line(_ runs: (String, TerminalRGB, Bool)...) -> Text {
        runs.reduce(Text(verbatim: "")) { text, run in
            Text("\(text)\(Text(verbatim: run.0).foregroundStyle(c(run.1)).bold(run.2))")
        }
    }

    private func c(_ rgb: TerminalRGB) -> Color {
        Color(.sRGB, red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255)
    }

    var body: some View {
        let p = style.palette(dark: scheme == .dark)
        let size = CGFloat(style.fontSize)
        let font = style.fontFamily.map { Font.custom($0, size: size) } ?? .system(size: size, design: .monospaced)
        let spacing = size * CGFloat(style.lineHeight) / 100
        VStack(alignment: .leading, spacing: spacing) {
            line(("> ", p.ansi[8], false), ("Add a find bar to the terminal", p.foreground, false))
            line(("⏺ ", p.ansi[2], false), ("Update", p.foreground, true), ("(Sources/TerminalView.swift:42)", p.foreground, false))
            line(("  41 -   var isVisible: Bool", p.ansi[1], false))
            line(("  41 +   var isVisible: Bool = true", p.ansi[2], false))
            line(("✻ Thinking… ", p.ansi[6], false), ("(esc to interrupt)", p.ansi[8], false))
            HStack(spacing: 4) {
                ForEach(0..<16, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 3).fill(c(p.ansi[i])).frame(width: 14, height: 14)
                }
            }
            .padding(.top, 4)
            .accessibilityHidden(true)
        }
        .font(font)
        .lineLimit(1)
        .padding(.horizontal, CGFloat(style.paddingX))
        .padding(.vertical, CGFloat(style.paddingY))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(c(p.background).opacity(style.backgroundOpacity ?? 0.6),
                    in: RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous).strokeBorder(JC.Fill.hairline, lineWidth: 1))
        .padding(.vertical, 10)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview of the \(style.preset.title) terminal style")
    }
}
