import SwiftUI
import AVFoundation
import UIKit

struct PairingView: View {
    @Environment(AppModel.self) private var model
    @State private var step: Step = .scan
    @State private var cameraAllowed: Bool?
    @State private var showPaste = false
    @State private var pasted = ""
    @State private var pairingTask: Task<Void, Never>?
    @State private var pairedID: String?
    /// True when another computer is being added from a sheet (a Cancel button, and the
    /// notifications step only if they are still off).
    var adding = false

    init(adding: Bool = false) { self.adding = adding }

    enum Step: Equatable {
        case scan
        case starting
        case waiting(code: String)
        case notifications
        case failed(String)
    }

    var body: some View {
        VStack(spacing: 0) {
            if adding {
                HStack {
                    Button("Cancel") { pairingTask?.cancel(); model.dismiss(.addComputer) }
                        .foregroundStyle(JC.accent)
                    Spacer()
                }
                .padding(.top, 16)
            }
            Text(adding ? "Add a computer" : "Pair with a computer").font(.title.weight(.bold)).foregroundStyle(JC.text).padding(.top, adding ? 24 : 48)
            Text("On your Mac or PC open JoinerCode Settings, Devices, Add phone.")
                .font(.subheadline).foregroundStyle(JC.text2).multilineTextAlignment(.center)
                .padding(.top, 8).padding(.horizontal, 24)
            Spacer(minLength: 16)
            switch step {
            case .scan: scanner
            case .starting: ProgressView().controlSize(.large)
            case .waiting(let code): waiting(code)
            case .notifications: notificationsStep
            case .failed(let message): failed(message)
            }
            Spacer(minLength: 16)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await checkCamera() }
        .sheet(isPresented: $showPaste) { pasteSheet }
    }

    // MARK: Steps

    @ViewBuilder private var scanner: some View {
        VStack(spacing: 20) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.black)
                if cameraAllowed == true, QRScanner.isSupported {
                    QRScanner { begin(qr: $0) }
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else {
                    Text(cameraAllowed == false ? "Camera access is off. Turn it on in Settings, or paste the code."
                                                : "Scanning is not available here. Paste the code instead.")
                        .font(.subheadline).foregroundStyle(JC.text2).multilineTextAlignment(.center).padding(24)
                }
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(JC.accent, lineWidth: 2).padding(20)
                    .allowsHitTesting(false)
            }
            .frame(width: 280, height: 280)
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(JC.line))
            .accessibilityLabel("QR code scanner")
            Button("Paste pairing code") { showPaste = true }
                .font(.body).foregroundStyle(JC.accent)
        }
    }

    private func waiting(_ code: String) -> some View {
        VStack(spacing: 14) {
            Text("Both screens must show").font(.subheadline).foregroundStyle(JC.text2)
            Text(code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code)
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
                .tracking(6).foregroundStyle(JC.text)
                .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
            HStack(spacing: 8) {
                ProgressView()
                Text("Waiting for you to confirm on the computer").font(.subheadline).foregroundStyle(JC.text2)
            }
            .padding(.top, 8)
            Button("Cancel") { cancel() }.foregroundStyle(JC.accent).padding(.top, 12)
            Text("Keys stay on this iPhone.").font(.footnote).foregroundStyle(JC.text2)
        }
    }

    private var notificationsStep: some View {
        VStack(spacing: 16) {
            Image(systemName: "bell.badge").font(.system(size: JC.heroIcon, weight: .light)).foregroundStyle(JC.text)
            Text("Get told when an agent needs you").font(.title3.weight(.semibold)).foregroundStyle(JC.text)
                .multilineTextAlignment(.center)
            Text("Approve or answer from the lock screen. Risky commands still need Face ID.")
                .font(.subheadline).foregroundStyle(JC.text2).multilineTextAlignment(.center)
            Button("Turn on notifications") {
                Task { await model.enableNotifications(); model.pairingFinished(computerID: pairedID) }
            }
            .buttonStyle(PrimaryButtonStyle()).padding(.top, 8)
            Button("Not now") { model.pairingFinished(computerID: pairedID) }.foregroundStyle(JC.text2)
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: JC.heroIcon, weight: .light)).foregroundStyle(JC.red)
            Text("Couldn't pair").font(.title3.weight(.semibold)).foregroundStyle(JC.text)
            Text(message).font(.subheadline).foregroundStyle(JC.text2).multilineTextAlignment(.center)
            Button("Try again") { step = .scan }.buttonStyle(PrimaryButtonStyle())
        }
    }

    private var pasteSheet: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Pairing code", text: $pasted)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Paste from clipboard") { pasted = UIPasteboard.general.string ?? pasted }
                } footer: { Text("For debugging. The code comes from the QR on your computer.") }
            }
            .navigationTitle("Pairing code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showPaste = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pair") {
                        let value = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        pasted = ""; showPaste = false
                        if !value.isEmpty { begin(qr: value) }
                    }
                    .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: Logic

    private func checkCamera() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: cameraAllowed = true
        case .notDetermined: cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
        default: cameraAllowed = false
        }
    }

    private func begin(qr: String) {
        guard step == .scan else { return }
        step = .starting
        Haptics.tap()
        let flow = model.pairing
        pairingTask = Task {
            do {
                let pending = try await flow.start(qr: qr, deviceName: UIDevice.current.name)
                step = .waiting(code: pending.code)
                let id = try await pending.result()
                Haptics.success()
                pairedID = id
                if model.notificationsAllowed {
                    model.pairingFinished(computerID: id)
                } else {
                    step = .notifications
                }
            } catch is CancellationError {
                step = .scan
            } catch {
                Haptics.error()
                step = .failed(error.localizedDescription)
            }
        }
    }

    private func cancel() {
        pairingTask?.cancel()
        step = .scan
    }
}
