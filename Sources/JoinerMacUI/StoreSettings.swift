import SwiftUI
import AppKit
import JoinerProtocol
import UniformTypeIdentifiers

/// What `store_credentials status` returns.
struct StoreCredentialStatus: Equatable {
    struct StandardKey: Equatable, Identifiable { var keyID: String; var path: String; var id: String { keyID } }
    var ascKeyID: String?
    var ascIssuerID: String?
    var playEmail: String?
    var standardKeys: [StandardKey] = []

    static func parse(_ text: String) -> StoreCredentialStatus? {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return nil }
        var s = StoreCredentialStatus()
        if let a = obj["asc"] as? [String: Any] {
            s.ascKeyID = a["keyID"] as? String
            s.ascIssuerID = (a["issuerID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        s.playEmail = (obj["play"] as? [String: Any])?["email"] as? String
        s.standardKeys = (obj["standardKeys"] as? [[String: String]] ?? []).compactMap {
            guard let k = $0["keyID"], let p = $0["path"] else { return nil }
            return StandardKey(keyID: k, path: p)
        }
        return s
    }
}

/// Settings > Advanced, App Store Connect: the API key (key ID, issuer ID, .p8) and an optional Google Play service
/// account. The daemon reads the chosen files and stores them in the Keychain, so the secret never
/// goes through a tool call.
struct AppStoreConnectCards: View {
    @Environment(AppModel.self) private var model
    @State private var status: StoreCredentialStatus?
    @State private var keyID = ""
    @State private var issuerID = ""
    @State private var p8Path = ""
    @State private var playPath = ""
    @State private var playPackage = ""
    @State private var ascMessage: String?
    @State private var ascOK = true
    @State private var playMessage: String?
    @State private var playOK = true
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsCard("App Store Connect", footer: ascFooter) {
                if let id = status?.ascKeyID {
                    SettingsRow(title: "Connected key", subtitle: status?.ascIssuerID.map { "Issuer \($0)" } ?? "Individual key, no issuer") {
                        Text(id).font(JC.mono(JC.Size.bodySmall)).foregroundStyle(JC.secondaryStrong)
                    }
                    SettingsRow(title: "Check the key", subtitle: "Asks App Store Connect for your apps.") {
                        HStack(spacing: 8) {
                            Button("Test connection") { run("test_asc", [:]) { ascMessage = $0.text; ascOK = $0.ok } }.settingsButton().disabled(busy)
                            Button("Remove") { run("delete_asc", [:]) { ascMessage = $0.text; ascOK = $0.ok } }.settingsDestructiveButton().disabled(busy)
                        }
                    }
                } else {
                    SettingsRow(title: "Not set up", subtitle: "Create a key under Users and Access › Integrations › App Store Connect API.") { EmptyView() }
                }
                if let keys = status?.standardKeys, !keys.isEmpty {
                    SettingsRow(title: "Keys in ~/.appstoreconnect/private_keys", subtitle: "Pick one to fill in the key ID and file.") {
                        HStack(spacing: 6) {
                            ForEach(keys) { k in
                                Button(k.keyID) { keyID = k.keyID; p8Path = k.path }.settingsButton()
                            }
                        }
                    }
                }
                SettingsRow(title: "Key ID") { TextField("ABC123DEFG", text: $keyID).settingsField(width: 220, mono: true) }
                SettingsRow(title: "Issuer ID", subtitle: "Leave empty for an individual key.") {
                    TextField("00000000-0000-0000-0000-000000000000", text: $issuerID).settingsField(width: 300, mono: true)
                }
                SettingsRow(title: ".p8 file", subtitle: p8Path.isEmpty ? "AuthKey_<key id>.p8" : (p8Path as NSString).abbreviatingWithTildeInPath) {
                    Button("Choose") { choose(types: ["p8"], start: "~/.appstoreconnect/private_keys") { p8Path = $0; adoptKeyID($0) } }.settingsButton()
                }
                SettingsRow(title: status?.ascKeyID == nil ? "Save to Keychain" : "Replace the key") {
                    Button("Save") { saveASC() }.settingsPrimaryButton()
                        .disabled(busy || keyID.trimmingCharacters(in: .whitespaces).isEmpty || p8Path.isEmpty)
                }
                if let m = ascMessage { SettingsRow(title: m) { EmptyView() }.foregroundStyle(ascOK ? JC.greenText : JC.redText) }
            }

            SettingsCard("Google Play (optional)", footer: "Create a service account in Google Cloud, invite its email in Play Console › Users and permissions, and download the JSON key. Without it, store uploads for Android are off.") {
                if let email = status?.playEmail {
                    SettingsRow(title: "Service account", subtitle: email) {
                        Button("Remove") { run("delete_play", [:]) { playMessage = $0.text; playOK = $0.ok } }.settingsDestructiveButton().disabled(busy)
                    }
                    SettingsRow(title: "Check access", subtitle: "Optionally with an application id.") {
                        HStack(spacing: 8) {
                            TextField("com.example.app", text: $playPackage).settingsField(width: 200, mono: true)
                            Button("Test connection") {
                                var args: [String: any Sendable] = [:]
                                if !playPackage.isEmpty { args["package"] = playPackage }
                                run("test_play", args) { playMessage = $0.text; playOK = $0.ok }
                            }.settingsButton().disabled(busy)
                        }
                    }
                } else {
                    SettingsRow(title: "Not set up") { EmptyView() }
                }
                SettingsRow(title: "Service account JSON", subtitle: playPath.isEmpty ? "Not chosen" : (playPath as NSString).abbreviatingWithTildeInPath) {
                    HStack(spacing: 8) {
                        Button("Choose") { choose(types: ["json"], start: "~/Downloads") { playPath = $0 } }.settingsButton()
                        Button("Save") { run("save_play", ["jsonPath": playPath]) { playMessage = $0.text; playOK = $0.ok; if $0.ok { playPath = "" } } }
                            .settingsPrimaryButton().disabled(busy || playPath.isEmpty)
                    }
                }
                if let m = playMessage { SettingsRow(title: m) { EmptyView() }.foregroundStyle(playOK ? JC.greenText : JC.redText) }
            }
        }
        .task { await refresh() }
    }

    private var ascFooter: String {
        "The key is stored in your Keychain. JoinerCode reads the file once and never shows it. Agents use it through the asc_ and store_ tools."
    }

    private func adoptKeyID(_ path: String) {
        let name = (path as NSString).lastPathComponent
        if keyID.isEmpty, name.hasPrefix("AuthKey_"), name.hasSuffix(".p8") { keyID = String(name.dropFirst(8).dropLast(3)) }
    }

    private func choose(types: [String], start: String, _ done: @escaping (String) -> Void) {
        let p = NSOpenPanel()
        p.allowedContentTypes = types.compactMap { UTType(filenameExtension: $0) }
        p.canChooseDirectories = false
        p.directoryURL = URL(fileURLWithPath: (start as NSString).expandingTildeInPath)
        p.showsHiddenFiles = true
        if p.runModal() == .OK, let u = p.url { done(u.path) }
    }

    private func saveASC() {
        var args: [String: any Sendable] = ["keyID": keyID.trimmingCharacters(in: .whitespaces), "p8Path": p8Path]
        if !issuerID.trimmingCharacters(in: .whitespaces).isEmpty { args["issuerID"] = issuerID.trimmingCharacters(in: .whitespaces) }
        run("save_asc", args) { r in
            ascMessage = r.text; ascOK = r.ok
            if r.ok { p8Path = ""; keyID = ""; issuerID = "" }
        }
    }

    private func run(_ action: String, _ extra: [String: any Sendable], done: @escaping (ToolReply) -> Void) {
        busy = true
        var args = extra
        args["action"] = action
        Task {
            let r = await model.tools.call("store_credentials", args, timeout: .seconds(60))
            done(r)
            await refresh()
            busy = false
        }
    }

    private func refresh() async {
        let r = await model.tools.call("store_credentials", ["action": "status"], timeout: .seconds(15))
        status = r.ok ? StoreCredentialStatus.parse(r.text) : nil
        if !r.ok { ascMessage = r.text; ascOK = false }
    }
}
