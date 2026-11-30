import SwiftUI

/// Picks the notification tone for one kind of notification. Tapping a tone plays it.
struct SoundPickerView: View {
    let kind: NotificationSounds.Kind
    @State private var tones: [NotificationSounds.Tone] = []
    @State private var selected = NotificationSounds.defaultTone
    @State private var error: String?

    var body: some View {
        List {
            Section {
                row(NotificationSounds.defaultTone)
                row(NotificationSounds.noTone)
            }
            Section {
                if tones.isEmpty {
                    Text("This iPhone didn't share its alert tones. Default and None still work.")
                        .font(.footnote).foregroundStyle(JC.text2).hairlineRow()
                }
                ForEach(tones) { row($0) }
            } header: { SectionLabel("iPhone tones") }
            if let error {
                Text(error).font(.footnote).foregroundStyle(JC.red).hairlineRow()
            }
        }
        .hairlineList()
        .navigationTitle(kind.title)
        .toolbarTitleDisplayMode(.inline)
        .task {
            selected = NotificationSounds.current(kind)
            tones = await Task.detached { NotificationSounds.systemTones() }.value
        }
    }

    private func row(_ tone: NotificationSounds.Tone) -> some View {
        Button {
            NotificationSounds.preview(tone)
            do { try NotificationSounds.choose(tone, for: kind); selected = tone; error = nil }
            catch { self.error = "Couldn't use that tone." }
        } label: {
            HStack {
                Text(tone.name).foregroundStyle(JC.text)
                Spacer()
                if tone.id == selected.id {
                    Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(JC.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hairlineRow()
    }
}
