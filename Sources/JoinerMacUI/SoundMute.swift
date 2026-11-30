import AppKit
import CoreAudio
import Darwin
import Observation
import JoinerTerminal
import SwiftUI

/// One switch that silences everything JoinerCode makes: its own beeps and notification sounds, and
/// the audio of every simulator and emulator, agent process and browser it runs.
///
/// The app's own sounds check `TerminalSound.muted`. Other processes are muted with a Core Audio
/// process tap whose mute behavior is `.muted`: while the tap exists, macOS drops those processes'
/// output. Nothing reads the tap. macOS asks once for "System Audio Recording" permission, which
/// creating any tap needs; without it the app still goes quiet, but simulators keep their sound.
@MainActor
@Observable
final class SoundMute {
    static let shared = SoundMute()
    nonisolated static let defaultsKey = "muteAllSound"

    private(set) var isMuted: Bool
    /// Set when macOS refused the tap (permission denied); the UI points to Privacy & Security.
    private(set) var tapProblem: String?
    /// How many outside processes are muted right now (simulators, emulators, agent tools).
    private(set) var mutedProcesses = 0

    @ObservationIgnored private let muter = ProcessAudioMuter()

    private init() {
        isMuted = UserDefaults.standard.bool(forKey: Self.defaultsKey)
        TerminalSound.muted = isMuted
        muter.onChange = { count, problem in
            Task { @MainActor in
                SoundMute.shared.mutedProcesses = count
                SoundMute.shared.tapProblem = problem
            }
        }
        if isMuted { muter.start() }
    }

    func toggle() { setMuted(!isMuted) }

    func setMuted(_ muted: Bool) {
        guard muted != isMuted else { return }
        isMuted = muted
        UserDefaults.standard.set(muted, forKey: Self.defaultsKey)
        TerminalSound.muted = muted
        if muted { muter.start() } else { muter.stop(); mutedProcesses = 0; tapProblem = nil }
    }

    static func openAudioPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Keeps a muting process tap over every audio process that belongs to JoinerCode. Runs on its own
/// serial queue and wakes only when Core Audio's process list changes (a process starts or stops
/// using audio), never on a timer.
final class ProcessAudioMuter: @unchecked Sendable {
    /// Called on the muter's queue with the muted process count and a problem to show, if any.
    var onChange: (@Sendable (Int, String?) -> Void)?

    private let queue = DispatchQueue(label: "joinercode.sound-mute", qos: .utility)
    private var running = false
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapped: [AudioObjectID] = []
    private var listener: AudioObjectPropertyListenerBlock?
    private let ownPID = getpid()

    private static let processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
            listener = block
            var address = Self.processListAddress
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            refresh()
        }
    }

    func stop() {
        queue.async { [self] in
            guard running else { return }
            running = false
            if let block = listener {
                var address = Self.processListAddress
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            }
            listener = nil
            destroyTap()
        }
    }

    /// Re-reads the audio process list and moves the tap onto JoinerCode's processes. On the queue.
    private func refresh() {
        guard running else { return }
        let wanted = Self.audioProcesses().filter { belongsToJoinerCode($0.pid) }.map(\.object).sorted()
        guard wanted != tapped || (tapID == kAudioObjectUnknown && !wanted.isEmpty) else { return }
        destroyTap()
        guard !wanted.isEmpty else { onChange?(0, nil); return }
        let description = CATapDescription(stereoMixdownOfProcesses: wanted)
        description.name = "JoinerCode mute"
        description.isPrivate = true
        description.muteBehavior = .muted
        var id = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &id)
        if status == noErr, id != kAudioObjectUnknown {
            tapID = id
            tapped = wanted
            onChange?(wanted.count, nil)
        } else {
            // Remember what we tried so a refused tap isn't retried on every process list change;
            // the next change in the set tries again (after the user grants permission, say).
            tapped = wanted
            onChange?(0, "Simulators and other processes can't be muted until JoinerCode is allowed under System Audio Recording in Privacy & Security.")
        }
    }

    private func destroyTap() {
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        tapped = []
    }

    // MARK: Which processes

    /// JoinerCode itself and anything it started (the daemon, agents and their tools, Chrome for the
    /// browser panel, emulators), iOS simulators (their processes run from CoreSimulator paths or
    /// under `launchd_sim`), Simulator.app and Android emulators however they were started.
    private func belongsToJoinerCode(_ pid: pid_t) -> Bool {
        var current = pid
        for depth in 0..<24 {
            if current == ownPID { return true }
            if let path = Self.path(of: current) {
                if path.contains("/CoreSimulator/") || path.contains("/Simulator.app/") || path.hasSuffix("/joinerd") { return true }
                if depth == 0, path.contains("qemu-system") || path.contains("/emulator/") { return true }
            }
            if Self.name(of: current) == "launchd_sim" { return true }
            guard let parent = Self.parent(of: current), parent > 1, parent != current else { return false }
            current = parent
        }
        return false
    }

    private static func audioProcesses() -> [(object: AudioObjectID, pid: pid_t)] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var processListAddress = Self.processListAddress
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &processListAddress, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &processListAddress, 0, nil, &size, &objects) == noErr else { return [] }
        var pidAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                    mScope: kAudioObjectPropertyScopeGlobal,
                                                    mElement: kAudioObjectPropertyElementMain)
        return objects.compactMap { object in
            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(object, &pidAddress, 0, nil, &pidSize, &pid) == noErr, pid > 0 else { return nil }
            return (object, pid)
        }
    }

    private static func path(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func name(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}

// MARK: Views

/// A round speaker button that mutes and unmutes JoinerCode, for the Devices panel header.
struct MuteButton: View {
    private var mute: SoundMute { .shared }

    var body: some View {
        Button { mute.toggle() } label: {
            Image(systemName: mute.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(JC.ui(JC.Size.footnote, weight: .bold))
                .foregroundStyle(mute.isMuted ? JC.amber : Color.primary)
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
                .background(Capsule().fill(JC.Fill.control))
        }
        .buttonStyle(.plain)
        .help(mute.isMuted ? "Unmute JoinerCode and its simulators (⌥⌘M)" : "Mute JoinerCode and its simulators (⌥⌘M)")
        .accessibilityLabel(mute.isMuted ? "Unmute JoinerCode" : "Mute JoinerCode")
    }
}

/// Control > Mute All Sound, with a check mark while muted.
struct MuteMenuItem: View {
    private var mute: SoundMute { .shared }

    var body: some View {
        Toggle("Mute All Sound", isOn: Binding(get: { mute.isMuted }, set: { mute.setMuted($0) }))
            .keyboardShortcut("m", modifiers: [.command, .option])
    }
}

/// The note under a mute switch: what is muted, or why simulators can't be.
struct MuteStatusNote: View {
    private var mute: SoundMute { .shared }

    var body: some View {
        if let problem = mute.tapProblem {
            VStack(alignment: .leading, spacing: 4) {
                Text(problem).font(JC.ui(JC.Size.caption)).foregroundStyle(JC.amber)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open Privacy & Security") { SoundMute.openAudioPrivacySettings() }
                    .buttonStyle(.link).font(JC.ui(JC.Size.caption))
            }
        } else if mute.isMuted {
            Text(mute.mutedProcesses == 0
                 ? "Muted. Simulators, emulators and agent tools go quiet as soon as they play anything."
                 : "Muted, including \(mute.mutedProcesses) \(mute.mutedProcesses == 1 ? "process" : "processes") playing sound.")
                .font(JC.ui(JC.Size.caption)).foregroundStyle(JC.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
