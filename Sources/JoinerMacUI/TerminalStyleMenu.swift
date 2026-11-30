import SwiftUI
import JoinerTerminal

/// View › Terminal Style: the three presets as checkable items. A view of its own so the check
/// follows `TerminalStyleStore`.
struct TerminalStyleMenu: View {
    private var store: TerminalStyleStore { .shared }

    var body: some View {
        Menu("Terminal Style") {
            ForEach(TerminalStyle.Preset.allCases) { p in
                Toggle(p.title, isOn: Binding(get: { store.choice.preset == p }, set: { if $0 { store.select(p) } }))
            }
        }
    }
}
