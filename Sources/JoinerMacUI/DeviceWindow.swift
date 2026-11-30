import SwiftUI
import AppKit
import JoinerProtocol

/// Which device a pop-out window shows, and the project it was opened from (for saving screenshots
/// and naming the holder).
struct DeviceWindowKey: Codable, Hashable, Sendable {
    static let windowID = "device"
    var udid: String
    var projectID: ProjectID
}

/// A simulator or emulator in its own window, sized to fit whatever size the window is. The Devices
/// panel shows a placeholder while it's open. Closes itself when the device shuts down.
struct DeviceWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    let key: DeviceWindowKey?
    @State private var seen = false
    /// Float above other apps' windows, for watching the device while working elsewhere.
    @AppStorage("deviceWindowOnTop") private var onTop = false
    @State private var window: NSWindow?

    private var lease: DeviceLease? { key.flatMap { k in model.bootedDevices.first { $0.id == k.udid } } }
    private var project: Project? {
        guard let key else { return nil }
        if let p = model.store.project(key.projectID) { return p }
        return lease?.holderSessionID.flatMap { model.store.session($0) }.flatMap { model.store.project($0.projectID) }
    }

    var body: some View {
        GeometryReader { g in
            if let lease, let project {
                DeviceTile(lease: lease, scale: fit(g.size, wide: model.wideDevices.contains(lease.id)), project: project, poppedOut: true)
                    .frame(width: g.size.width, height: g.size.height)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "iphone.slash").font(JC.ui(JC.Size.display)).foregroundStyle(JC.secondary)
                    Text("This device isn't running.").font(JC.ui(JC.Size.small)).foregroundStyle(JC.secondary)
                }
                .frame(width: g.size.width, height: g.size.height)
            }
        }
        .padding(16)
        .padding(.top, 14)
        .overlay(alignment: .topTrailing) {
            Button { onTop.toggle() } label: {
                Image(systemName: onTop ? "pin.fill" : "pin").font(JC.ui(JC.Size.caption))
                    .foregroundStyle(onTop ? JC.blueText : JC.secondaryStrong)
                    .frame(width: 26, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(onTop ? "Stop keeping this window on top" : "Keep this window on top of other apps")
            .accessibilityLabel("Keep on top")
            .padding(.top, 6).padding(.trailing, 8)
        }
        .background(WindowReader { window = $0 })
        .onChange(of: window) { applyLevel() }
        .onChange(of: onTop) { applyLevel() }
        .frame(minWidth: 220, minHeight: 320)
        .background(Color(hex: "#151518"))
        .preferredColorScheme(.dark)
        .navigationTitle(lease?.name ?? "Device")
        .onAppear { if let key { model.poppedDevices.insert(key.udid) } }
        .onDisappear { if let key { model.poppedDevices.remove(key.udid) } }
        .onChange(of: lease == nil, initial: true) { _, gone in
            // Close once a device that was showing shuts down; at launch the device list may
            // not have arrived yet, so a window restored for a device not seen yet stays a moment.
            if !gone { seen = true } else if seen { close() }
        }
        .task {
            try? await Task.sleep(for: .seconds(8))
            if lease == nil { close() }
        }
    }

    /// Closes this window by its key, and by hand if it is still up after that.
    private func close() {
        if let key { dismissWindow(id: DeviceWindowKey.windowID, value: key) }
        DispatchQueue.main.async { [window] in if window?.isVisible == true { window?.close() } }
    }

    private func applyLevel() { window?.level = onTop ? .floating : .normal }

    /// The largest frame scale that fits the window, leaving room for the name and controls.
    private func fit(_ size: CGSize, wide: Bool) -> CGFloat {
        let w = wide ? DeviceFrame.wideTileWidth : DeviceFrame.screen.width + 2 * DeviceFrame.inset
        let h = (wide ? DeviceFrame.wideScreenWidth * 9 / 19.5 : DeviceFrame.screen.height) + 2 * DeviceFrame.inset
        let byWidth = size.width / w
        let byHeight = (size.height - DevicesPanel.tileChrome) / h
        return max(0.5, min(byWidth, byHeight, 4))
    }
}

/// Hands back the NSWindow a view is in.
struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView { Probe(found) }
    func updateNSView(_ v: NSView, context: Context) {}
    final class Probe: NSView {
        let found: (NSWindow?) -> Void
        init(_ found: @escaping (NSWindow?) -> Void) { self.found = found; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let w = window
            DispatchQueue.main.async { [found] in found(w) }
        }
    }
}

