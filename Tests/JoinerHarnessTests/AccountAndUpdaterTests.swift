import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct AccountProvisionerTests {
    @Test func linksSharedItemsAndNeverCredentials() throws {
        let home = tempDir("home"), root = tempDir("root"), fm = FileManager.default
        let src = home.appending(path: ".claude")
        try fm.createDirectory(at: src.appending(path: "skills"), withIntermediateDirectories: true)
        try fm.createDirectory(at: src.appending(path: "projects"), withIntermediateDirectories: true)
        for f in ["CLAUDE.md", "settings.json", ".credentials.json", "history.jsonl"] {
            try "x".write(to: src.appending(path: f), atomically: true, encoding: .utf8)
        }
        try #"{"mcpServers":{"ledger":{"command":"x"}},"oauthAccount":{"emailAddress":"a@b.c"}}"#
            .write(to: home.appending(path: ".claude.json"), atomically: true, encoding: .utf8)

        let p = AccountProvisioner(paths: HarnessPaths(supportRoot: root), home: home)
        let report = try p.provision(accountID: "acct1", harness: BuiltinManifests.claude)
        let dir = URL(fileURLWithPath: report.directory)
        #expect(dir.path.hasSuffix("accounts/acct1/claude"))
        #expect(Set(report.linked) == ["CLAUDE.md", "settings.json", "skills"])
        #expect(try fm.destinationOfSymbolicLink(atPath: dir.appending(path: "skills").path) == src.appending(path: "skills").path)
        for never in [".credentials.json", "history.jsonl", "projects"] {
            #expect(!fm.fileExists(atPath: dir.appending(path: never).path), "\(never) must not be linked")
        }
        #expect(report.seededMCPServers == ["ledger"])
        let cj = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appending(path: ".claude.json"))) as? [String: Any])
        #expect(cj["oauthAccount"] == nil)
        #expect((cj["mcpServers"] as? [String: Any])?["ledger"] != nil)

        // Idempotent; real files are never replaced.
        try fm.removeItem(at: dir.appending(path: "CLAUDE.md"))
        try "mine".write(to: dir.appending(path: "CLAUDE.md"), atomically: true, encoding: .utf8)
        let again = try p.provision(accountID: "acct1", harness: BuiltinManifests.claude)
        #expect(again.skippedExisting == ["CLAUDE.md"])
        #expect(try String(contentsOf: dir.appending(path: "CLAUDE.md"), encoding: .utf8) == "mine")
        #expect(again.seededMCPServers.isEmpty)
    }

    /// Antigravity: the account folder is agy's HOME. The real home shows through by links; `.gemini` is
    /// the account's own, with the settings shared and the login, conversations and history not.
    @Test func antigravityAccountMirrorsTheHomeButKeepsItsOwnLogin() throws {
        let home = tempDir("home"), root = tempDir("root"), fm = FileManager.default
        let cli = home.appending(path: ".gemini/antigravity-cli")
        try fm.createDirectory(at: cli.appending(path: "conversations"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: ".gemini/config/plugins"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Websites"), withIntermediateDirectories: true)
        for f in [".gitconfig", ".zshrc"] { try "x".write(to: home.appending(path: f), atomically: true, encoding: .utf8) }
        for f in ["settings.json", "antigravity-oauth-token", "history.jsonl"] {
            try "x".write(to: cli.appending(path: f), atomically: true, encoding: .utf8)
        }

        let p = AccountProvisioner(paths: HarnessPaths(supportRoot: root), home: home)
        let dir = URL(fileURLWithPath: try p.provision(accountID: "g1", harness: BuiltinManifests.agy).directory)
        for name in [".gitconfig", ".zshrc", "Websites"] {
            #expect(try fm.destinationOfSymbolicLink(atPath: dir.appending(path: name).path) == home.appending(path: name).path)
        }
        // .gemini is a real folder; only the shared items inside are links.
        #expect((try? fm.destinationOfSymbolicLink(atPath: dir.appending(path: ".gemini").path)) == nil)
        #expect(try fm.destinationOfSymbolicLink(atPath: dir.appending(path: ".gemini/config").path)
                == home.appending(path: ".gemini/config").path)
        #expect(try fm.destinationOfSymbolicLink(atPath: dir.appending(path: ".gemini/antigravity-cli/settings.json").path)
                == cli.appending(path: "settings.json").path)
        for never in ["antigravity-oauth-token", "history.jsonl", "conversations"] {
            #expect(!fm.fileExists(atPath: dir.appending(path: ".gemini/antigravity-cli/\(never)").path), "\(never) must not be shared")
        }

        // Something removed from the home goes from the mirror on the next launch.
        try fm.removeItem(at: home.appending(path: ".zshrc"))
        _ = try p.provision(accountID: "g1", harness: BuiltinManifests.agy)
        #expect((try? fm.destinationOfSymbolicLink(atPath: dir.appending(path: ".zshrc").path)) == nil)
        #expect(BuiltinManifests.agy.env["HOME"] == "{accountDir}")
    }

    @Test func manifestCannotForceCredentialSharing() throws {
        let home = tempDir("home"), root = tempDir("root")
        let src = home.appending(path: ".foo")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "secret".write(to: src.appending(path: ".credentials.json"), atomically: true, encoding: .utf8)
        let m = HarnessManifest(id: "foo", displayName: "Foo", glyph: "x", colorHex: "#000", executables: ["foo"],
                                statusStrategy: .heuristic, defaultConfigDir: "~/.foo", accountSharedItems: [".credentials.json"])
        let r = try AccountProvisioner(paths: HarnessPaths(supportRoot: root), home: home).provision(accountID: "a", harness: m)
        #expect(r.linked.isEmpty)
    }
}

@Suite struct UpdaterTests {
    @Test func semver() {
        #expect(SemanticVersion("2.1.303")! > SemanticVersion("2.1.99")!)
        #expect(SemanticVersion("v1.19.3")! > SemanticVersion("1.18.26")!)
        #expect(SemanticVersion("1.0.0")! > SemanticVersion("1.0.0-beta.2")!)
        #expect(SemanticVersion("1.0.0-beta.10")! > SemanticVersion("1.0.0-beta.2")!)
        #expect(SemanticVersion("1.2")! == SemanticVersion("1.2.0")!)
        #expect(SemanticVersion("abc") == nil)
        #expect(SemanticVersion.isUpdateAvailable(installed: "1.18.26", latest: "1.19.3"))
        #expect(!SemanticVersion.isUpdateAvailable(installed: "1.4.2", latest: "1.4.2"))
        #expect(!SemanticVersion.isUpdateAvailable(installed: nil, latest: "1.4.2"))
    }

    @Test func versionExtraction() {
        #expect(Versioning.extract("2.1.303 (Claude Code)", regex: #"(\d+\.\d+\.\d+)"#) == "2.1.303")
        #expect(Versioning.extract("pi v0.73.1", regex: nil) == "0.73.1")
        #expect(Versioning.extract("Antigravity CLI auto updater is running! Stable Version: 1.4.2. Rolled out to 100%",
                                   regex: #"Stable Version:\s*(\d+\.\d+\.\d+)"#) == "1.4.2")
    }

    @Test func checkAllUsesInjectedFetch() async {
        let reg = HarnessRegistry(paths: HarnessPaths(supportRoot: tempDir()), searchDirs: [fakeBin(["claude", "agy", "pi"])])
        let up = HarnessUpdater(registry: reg) { url in
            if url.host == "registry.npmjs.org" { return Data(#"{"name":"x","version":"9.9.9"}"#.utf8) }
            return Data("Antigravity CLI auto updater is running! Stable Version: 2.0.0. Rolled out to 100%".utf8)
        }
        let infos = await up.checkAll()
        #expect(infos.first { $0.id == "claude" }?.latestVersion == "9.9.9")
        #expect(infos.first { $0.id == "agy" }?.latestVersion == "2.0.0")
        #expect(infos.first { $0.id == "claude" }?.installedVersion == "1.2.3")
        #expect(infos.first { $0.id == "claude" }?.updateAvailable == true)
        #expect(infos.first { $0.id == "opencode" }?.latestVersion == nil)
    }

    @Test func detectsInstallMethodByPath() {
        let reg = HarnessRegistry(paths: HarnessPaths(supportRoot: tempDir()), searchDirs: [fakeBin(["claude"])])
        let up = HarnessUpdater(registry: reg) { _ in Data() }
        #expect(up.detectMethod("claude")?.id == "native")
        #expect(up.detectMethod("claude")?.command == ["{exe}", "update"])
        #expect(up.detectMethod("pi") == nil)
    }
}
