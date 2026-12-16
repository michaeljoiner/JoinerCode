import SwiftUI
import AppKit
import JoinerProtocol

/// Which store an upload goes to.
enum StoreTarget: String, Identifiable {
    case appStore, play
    var id: String { rawValue }
    var title: String { self == .appStore ? "App Store Connect" : "Google Play" }
}

/// Reads whether credentials exist, for the not-configured state.
@MainActor
private func credentialStatus(_ model: AppModel) async -> StoreCredentialStatus? {
    if model.isDemo { return StoreCredentialStatus(ascKeyID: "DEMO", ascIssuerID: nil, playEmail: "demo@example.iam", standardKeys: []) }
    let r = await model.tools.call("store_credentials", ["action": "status"], timeout: .seconds(15))
    return r.ok ? StoreCredentialStatus.parse(r.text) : nil
}

private struct NotConfiguredCard: View {
    let what: String
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        StudioCard(tint: JC.amber) {
            Text("\(what) is not set up").font(JC.ui(JC.Size.bodySmall, weight: .semibold))
            Text("Add the key in Settings > Advanced, under App Store Connect. It is stored in your Keychain.").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            StudioButton(title: "Open Settings") {
                UserDefaults.standard.set(SettingsView.Page.advanced.rawValue, forKey: "settingsPage")
                openSettings()
            }
        }
    }
}

/// Pre-flight, then upload listing text and screenshots from `.joiner/store`.
struct StoreUploadSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let project: Project
    let target: StoreTarget
    var onDone: () -> Void

    @State private var status: StoreCredentialStatus?
    @State private var preflight = ""
    @State private var ready = false
    @State private var appID = ""
    @State private var package = ""
    @State private var metadata = true
    @State private var screenshots = true
    @State private var running = false
    @State private var result: String?
    @State private var resultOK = true
    @State private var checked = false

    private var configured: Bool { target == .appStore ? status?.ascKeyID != nil : status?.playEmail != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Upload to \(target.title)").font(JC.ui(JC.Size.heading, weight: .semibold))
            if checked && !configured { NotConfiguredCard(what: target.title) }
            StudioCard {
                Text("Pre-flight").font(JC.ui(JC.Size.small, weight: .semibold))
                Text(preflight.isEmpty ? "Checking…" : preflight).font(JC.mono(JC.Size.caption)).foregroundStyle(ready ? JC.secondaryStrong : JC.amberText)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if target == .appStore {
                    TextField("App id (from asc_apps)", text: $appID).settingsField(width: 220, mono: true)
                } else {
                    TextField("Application id, com.example.app", text: $package).settingsField(width: 260, mono: true)
                }
                Toggle("Text", isOn: $metadata).toggleStyle(.checkbox)
                Toggle("Screenshots", isOn: $screenshots).toggleStyle(.checkbox)
            }
            Text(target == .appStore
                 ? "This replaces the screenshots in each set on the editable App Store version and overwrites its text."
                 : "This changes the main store listing and replaces the screenshots in each slot. Nothing is released; the edit only updates the listing.")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            if let result {
                ScrollView { Text(result).font(JC.mono(JC.Size.caption)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 140).foregroundStyle(resultOK ? JC.greenText : JC.redText)
            }
            HStack {
                Spacer()
                StudioButton(title: result == nil ? "Cancel" : "Close") { dismiss() }
                StudioButton(title: running ? "Uploading" : "Upload", filled: JC.blue) { upload() }
                    .disabled(running || !configured || !ready || (target == .appStore ? appID.isEmpty : package.isEmpty) || (!metadata && !screenshots))
            }
        }
        .padding(20).frame(width: 520)
        .task { await load() }
    }

    private func load() async {
        status = await credentialStatus(model)
        checked = true
        let cfg = StoreFiles.readConfig(root: project.rootPath)
        appID = cfg["ascAppId"] as? String ?? ""
        package = cfg["playPackage"] as? String ?? ""
        if model.isDemo { preflight = "en-US: APP_IPHONE_67 5\nReady to upload: yes"; ready = true; return }
        let r = await model.tools.call("store_preflight", ["project": project.rootPath], timeout: .seconds(60))
        preflight = r.text
        ready = r.ok
    }

    private func upload() {
        if model.isDemo { result = "Demo mode: nothing is uploaded."; return }
        running = true
        var args: [String: any Sendable] = ["platform": target == .appStore ? "ios" : "android", "confirm": true, "project": project.rootPath,
                                           "metadata": metadata, "screenshots": screenshots]
        if target == .appStore { args["appId"] = appID } else { args["package"] = package }
        Task {
            let r = await model.tools.call("store_upload", args, timeout: .seconds(1200))
            result = r.text; resultOK = r.ok
            running = false
            onDone()
        }
    }
}

/// Archive, export, upload and distribute through TestFlight. Heavy: the daemon holds the build lock.
struct TestFlightSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let project: Project

    @State private var status: StoreCredentialStatus?
    @State private var checked = false
    @State private var scheme = ""
    @State private var appID = ""
    @State private var groups = ""
    @State private var whatToTest = ""
    @State private var wait = true
    @State private var running = false
    @State private var result: String?
    @State private var resultOK = true
    @State private var started: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Ship to TestFlight").font(JC.ui(JC.Size.heading, weight: .semibold))
            if checked && status?.ascKeyID == nil { NotConfiguredCard(what: "App Store Connect") }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    TextField("Scheme", text: $scheme).settingsField(width: 200)
                    TextField("App id (from asc_apps)", text: $appID).settingsField(mono: true)
                }
                TextField("Beta groups, comma separated", text: $groups).settingsField()
                TextField("What to test", text: $whatToTest).settingsField()
                Toggle("Wait for processing and add to the groups", isOn: $wait).toggleStyle(.checkbox).font(JC.ui(JC.Size.small))
            }
            Text("Archives in Release, exports an app-store-connect .ipa and uploads it with your API key. The build lock is held while Xcode runs, so other builds wait. Processing takes 5 to 30 minutes and is checked with growing gaps.")
                .font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
            if running, let started {
                TimelineView(.periodic(from: started, by: 15)) { ctx in
                    Text("Running for \(Int(ctx.date.timeIntervalSince(started) / 60)) min").font(JC.ui(JC.Size.label)).foregroundStyle(JC.secondary)
                }
            }
            if let result {
                ScrollView { Text(result).font(JC.mono(JC.Size.caption)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 160).foregroundStyle(resultOK ? JC.greenText : JC.redText)
            }
            HStack {
                Spacer()
                StudioButton(title: running ? "Hide" : (result == nil ? "Cancel" : "Close")) { dismiss() }
                StudioButton(title: running ? "Running" : "Archive and upload", filled: JC.blue) { ship() }
                    .disabled(running || status?.ascKeyID == nil || scheme.isEmpty || appID.isEmpty)
            }
        }
        .padding(20).frame(width: 540)
        .task { await load() }
    }

    private func load() async {
        status = await credentialStatus(model)
        checked = true
        let cfg = StoreFiles.readConfig(root: project.rootPath)
        appID = cfg["ascAppId"] as? String ?? ""
        scheme = cfg["scheme"] as? String ?? ""
        groups = (cfg["betaGroups"] as? [String] ?? []).joined(separator: ", ")
    }

    private func ship() {
        if model.isDemo { result = "Demo mode: nothing is built."; return }
        running = true; started = .now; result = nil
        let list = groups.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var args: [String: any Sendable] = ["scheme": scheme, "appId": appID, "groups": list, "wait": wait, "confirm": true,
                                           "root": project.rootPath, "timeoutMinutes": 90]
        if !whatToTest.isEmpty { args["whatToTest"] = whatToTest }
        try? StoreFiles.updateConfig(root: project.rootPath, ["betaGroups": list.isEmpty ? nil : list])
        Task {
            let r = await model.tools.call("testflight_ship", args, timeout: .seconds(7200))
            result = r.text; resultOK = r.ok; running = false
        }
    }
}
