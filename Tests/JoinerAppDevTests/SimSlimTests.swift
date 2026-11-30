import Foundation
import Testing
@testable import JoinerAppDev

private func ok(_ s: String, exit: Int32 = 0) -> CommandResult { CommandResult(exitCode: exit, out: s) }

/// A runner answering simslim subcommands with the captured fixtures.
private func fixtureRunner() -> FakeRunner {
    FakeRunner { spec in
        let a = spec.arguments
        switch a.first {
        case "profiles": return ok(SimSlimFixtures.profiles)
        case "doctor" where a.contains("--list"): return ok(SimSlimFixtures.doctorList)
        case "doctor": return ok(SimSlimFixtures.doctorSlim, exit: 1)
        case "list": return ok(SimSlimFixtures.listBooted)
        case "status": return ok(a.contains("--dropped") ? SimSlimFixtures.statusPartial : SimSlimFixtures.statusSlim)
        case "measure": return ok(SimSlimFixtures.measureSlim)
        case "enable": return ok(SimSlimFixtures.enableStore)
        default: return ok("Done.")
        }
    }
}

private let catalog: SimSlimCatalog = {
    let cats = try! JSONDecoder().decode([SimSlimCategory].self, from: Data(SimSlimFixtures.profiles.utf8))
    let feats = try! JSONDecoder().decode([SimSlimFeature].self, from: Data(SimSlimFixtures.doctorList.utf8))
    return SimSlimCatalog(categories: cats, features: feats)
}()

@Suite struct SimSlimWrapperTests {
    @Test func parsesEveryCommandFromRealOutput() async throws {
        let runner = fixtureRunner()
        let s = SimSlim(runner: runner, executable: "/opt/homebrew/bin/simslim")
        let list = try await s.list(bootedOnly: true)
        #expect(list.count == 2)
        #expect(list[0].managedDisabled == 173 && list[0].memory?.bytes == 791_698_432 && list[0].isBooted)
        #expect(list[1].managedDisabled == 0 && list[1].memory?.processes == 210)
        #expect(runner.calls.last?.arguments == ["list", "--booted", "--json"])
        #expect(runner.calls.last?.executable == "/opt/homebrew/bin/simslim")

        let c = try await s.catalog()
        #expect(c.categoryIDs == ["widgets", "icloud", "store", "web", "health", "other"])
        #expect(c.category("widgets")?.approxMemoryMB == 675)
        #expect(c.feature("push")?.labels == ["com.apple.apsd"])

        let st = try await s.status("U", dropped: true)
        #expect(st.managedDisabled == 159 && st.verdict == "partially slim" && st.dropped?.count == 15)
        #expect(try await s.measure("U").bytes == 791_911_424)

        // doctor exits 1 when a feature is broken but still prints its JSON.
        let doc = try await s.doctor("U", requires: ["push", "storekit"])
        #expect(!doc.ok && doc.broken.map(\.id) == ["push", "storekit", "universal-links", "widgets"])
        #expect(doc.features[0].disabled == ["com.apple.apsd"])
        #expect(runner.calls.last?.arguments == ["doctor", "U", "--requires", "push,storekit", "--json"])

        let en = try await s.enable("U", ["store"])
        #expect(en.live && en.labels?.contains("com.apple.apsd") == true)
        #expect(runner.calls.last?.arguments == ["enable", "U", "store", "--json"])
    }

    @Test func onAndOffTakeNoJSONFlag() async throws {
        let runner = fixtureRunner()
        let s = SimSlim(runner: runner, executable: "simslim")
        try await s.on("U", except: ["store", "web"])
        #expect(runner.calls.last?.arguments == ["on", "U", "--except", "store,web"])
        try await s.on("U", noReboot: true)
        #expect(runner.calls.last?.arguments == ["on", "U", "--no-reboot"])
        try await s.on("U", preserveBootState: true)
        #expect(runner.calls.last?.arguments == ["on", "U", "--preserve-boot-state"])
        try await s.off("U")
        #expect(runner.calls.last?.arguments == ["off", "U"])
        #expect(runner.calls.allSatisfy { ($0.timeout ?? 0) > 0 })
    }

    @Test func failuresThrowAndEmptyDoctorRunsNothing() async throws {
        let runner = FakeRunner { _ in CommandResult(exitCode: 1, out: "", err: "simslim: flag provided but not defined: -json") }
        let s = SimSlim(runner: runner, executable: "simslim")
        await #expect(throws: AppDevError.self) { try await s.on("U") }
        await #expect(throws: AppDevError.self) { try await s.list() }
        let timedOut = SimSlim(runner: FakeRunner { _ in CommandResult(exitCode: 15, stdout: Data(), stderr: Data(), timedOut: true) }, executable: "simslim")
        await #expect(throws: AppDevError.timedOut(command: "simslim measure")) { try await timedOut.measure("U") }
        let before = runner.calls.count
        #expect(try await s.doctor("U", requires: []).ok)
        #expect(runner.calls.count == before)
        await #expect(throws: AppDevError.self) {
            try await SimSlim(runner: FakeRunner { _ in ok("not json") }, executable: "simslim").measure("U")
        }
    }

    @Test func locateFindsAnExecutableOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "simslim-locate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(SimSlim.locate(searchPaths: [dir.path], environmentPath: "") == nil)
        let bin = dir.appending(path: "simslim")
        try Data("#!/bin/sh\n".utf8).write(to: bin)
        #expect(SimSlim.locate(searchPaths: [dir.path], environmentPath: "") == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        #expect(SimSlim.locate(searchPaths: ["/nonexistent"], environmentPath: dir.path) == bin.path)
    }
}

@Suite struct SimSlimCatalogTests {
    @Test func needsMapToTheFewestCategories() {
        #expect(catalog.categories(for: "push") == ["store"])
        #expect(catalog.categories(for: "storekit") == ["store"])          // store covers all seven daemons
        #expect(catalog.categories(for: "wallet") == ["store"])            // passd: store is cheaper than other
        #expect(catalog.categories(for: "universal-links") == ["web"])
        #expect(catalog.categories(for: "homekit") == ["health"])
        #expect(catalog.categories(for: "icloud") == ["icloud"])           // a category id maps to itself
        #expect(catalog.categories(for: "nonsense").isEmpty)
        #expect(catalog.categories(for: ["universal-links", "push", "widgets"]) == ["widgets", "store", "web"])
    }

    @Test func setupFromStatusAndFromTheOfflineStore() throws {
        let partial = try JSONDecoder().decode(SimSlimStatus.self, from: Data(SimSlimFixtures.statusPartial.utf8))
        #expect(catalog.setup(from: partial) == SimSetup(mode: .slim, kept: ["store"]))
        let stock = try JSONDecoder().decode(SimSlimStatus.self, from: Data(SimSlimFixtures.statusStock.utf8))
        #expect(catalog.setup(from: stock).mode == .stock)

        #expect(catalog.setup(disabledLabels: []).mode == .stock)
        #expect(catalog.setup(disabledLabels: ["com.apple.unmanaged"]).mode == .stock)
        let s = catalog.setup(disabledLabels: ["com.apple.PosterBoard", "com.apple.cloudd", "com.apple.swcd"])
        #expect(s.mode == .slim && s.kept == ["store", "health", "other"])

        let plist = try PropertyListSerialization.data(fromPropertyList: ["com.apple.apsd": true, "com.apple.companionappd": false],
                                                       format: .xml, options: 0)
        #expect(SimSlim.parseDisabledStore(plist) == ["com.apple.apsd"])
        #expect(SimSlim.offlineDisabledLabels(udid: "../../etc") == nil)
    }

    @Test func savingCountsWhatStaysOff() {
        #expect(catalog.savingMB(keeping: []) == 675 + 100 + 80 + 50 + 135 + 225)
        #expect(catalog.savingMB(keeping: ["widgets", "other"]) == 100 + 80 + 50 + 135)
    }
}

@Suite struct SimModePolicyTests {
    @Test func slimByDefaultKeepingWhatTheProjectNeeds() {
        let p = SimModePolicy.plan(call: nil, keep: [], project: .auto, needs: ["push", "universal-links"], purpose: .agent, catalog: catalog)
        #expect(p.mode == .slim && p.keep == ["store", "web"])
        let bare = SimModePolicy.plan(call: nil, keep: [], project: .auto, needs: [], purpose: .agent, catalog: catalog)
        #expect(bare.mode == .slim && bare.keep.isEmpty)
    }

    @Test func storeMediaAndMissingSimslimAreStock() {
        #expect(SimModePolicy.plan(call: .slim, keep: [], project: .slim, needs: [], purpose: .storeMedia, catalog: catalog).mode == .stock)
        #expect(SimModePolicy.plan(call: .slim, keep: [], project: .auto, needs: [], purpose: .agent, catalog: nil).mode == .stock)
    }

    @Test func callBeatsProjectAndProjectBeatsAuto() {
        #expect(SimModePolicy.plan(call: .stock, keep: [], project: .slim, needs: [], purpose: .agent, catalog: catalog).mode == .stock)
        #expect(SimModePolicy.plan(call: nil, keep: [], project: .stock, needs: [], purpose: .agent, catalog: catalog).mode == .stock)
        let slim = SimModePolicy.plan(call: .slim, keep: ["icloud"], project: .stock, needs: ["push"], purpose: .agent, catalog: catalog)
        #expect(slim.mode == .slim && slim.keep == ["icloud", "store"])
    }

    @Test func autoGoesStockWhenKeepingLeavesLittleToSave() {
        // This six-category catalog saves 1265 MB; keeping widgets (675) and store (80) leaves 40% of it.
        let p = SimModePolicy.plan(call: nil, keep: [], project: .auto, needs: ["widgets", "app-clips", "wallet"], purpose: .agent, catalog: catalog)
        #expect(p.mode == .stock && p.keep == ["widgets", "store"])
        let light = SimModePolicy.plan(call: nil, keep: ["icloud"], project: .auto, needs: ["push", "health"], purpose: .agent, catalog: catalog)
        #expect(light.mode == .slim && light.keep == ["icloud", "store", "health"])
        // Always slim stays slim however much it keeps.
        #expect(SimModePolicy.plan(call: nil, keep: ["other"], project: .slim, needs: ["widgets"], purpose: .agent, catalog: catalog).mode == .slim)
    }

    @Test func transitionsPreferNoReboot() {
        let slim = SimPlan(mode: .slim, keep: ["store"], reason: "")
        let stock = SimPlan(mode: .stock, reason: "")
        let all = catalog.categoryIDs
        // Shut down: set up before the boot.
        #expect(SimModePolicy.transition(to: slim, from: nil, booted: false, explicit: false) == .prepareSlim(except: ["store"]))
        #expect(SimModePolicy.transition(to: stock, from: SimSetup(mode: .slim, kept: []), booted: false, explicit: false) == .prepareStock)
        #expect(SimModePolicy.transition(to: stock, from: SimSetup(mode: .stock, kept: all), booted: false, explicit: false) == .none)
        // Booted slim missing a category: on live.
        #expect(SimModePolicy.transition(to: slim, from: SimSetup(mode: .slim, kept: []), booted: true, explicit: false) == .enableLive(["store"]))
        #expect(SimModePolicy.transition(to: slim, from: SimSetup(mode: .slim, kept: ["store", "web"]), booted: true, explicit: false) == .none)
        // Booted stock, slim wanted: left alone unless asked for.
        #expect(SimModePolicy.transition(to: slim, from: SimSetup(mode: .stock, kept: all), booted: true, explicit: false) == .none)
        #expect(SimModePolicy.transition(to: slim, from: SimSetup(mode: .stock, kept: all), booted: true, explicit: true) == .slimLive(except: ["store"]))
        // Booted slim, stock wanted: reboot only when asked (or for store media); else turn on what it needs.
        #expect(SimModePolicy.transition(to: stock, from: SimSetup(mode: .slim, kept: []), booted: true, explicit: true) == .rebootStock)
        let autoStock = SimPlan(mode: .stock, keep: ["widgets"], reason: "")
        #expect(SimModePolicy.transition(to: autoStock, from: SimSetup(mode: .slim, kept: []), booted: true, explicit: false) == .enableLive(["widgets"]))
        #expect(SimModePolicy.transition(to: slim, from: nil, booted: true, explicit: true) == .none)
    }
}

@Suite struct SimNeedsTests {
    private func project(_ files: [String: Data]) throws -> String {
        let root = FileManager.default.temporaryDirectory.appending(path: "simneeds-\(UUID().uuidString)").path
        for (rel, data) in files {
            let path = root + "/" + rel
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: path))
        }
        return root
    }

    private func plist(_ d: [String: Any]) throws -> Data { try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0) }

    @Test func derivesNeedsFromEntitlementsInfoPlistsAndProjectFiles() throws {
        let root = try project([
            "App/App.entitlements": try plist([
                "aps-environment": "development",
                "com.apple.developer.associated-domains": ["applinks:example.com"],
                "com.apple.developer.icloud-container-identifiers": ["iCloud.com.example"],
                "com.apple.developer.healthkit": true,
                "com.apple.developer.siri": false,   // switched off: not a need
            ]),
            "App/Info.plist": try plist(["CFBundleName": "App", "NSSupportsLiveActivities": true]),
            "Widget/Info.plist": try plist(["NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]]),
            "App/Products.storekit": Data("{}".utf8),
            "App.xcodeproj/project.pbxproj": Data("SystemCapabilities = { com.apple.InAppPurchase = { enabled = 1; }; };".utf8),
            "node_modules/x/X.entitlements": try plist(["com.apple.developer.homekit": true]),   // skipped folder
        ])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let needs = SimNeeds.derive(root: root)
        #expect(needs.map(\.id) == ["push", "storekit", "icloud", "universal-links", "health", "widgets"])
        #expect(needs.first { $0.id == "storekit" }?.evidence.sorted() == ["App.xcodeproj/project.pbxproj", "App/Products.storekit"])
        #expect(needs.first { $0.id == "widgets" }?.evidence.sorted() == ["App/Info.plist", "Widget/Info.plist"])
    }

    @Test func xcodegenProjectTextCounts() throws {
        let root = try project(["project.yml": Data("targets:\n  App:\n    entitlements:\n      properties:\n        aps-environment: development\n".utf8)])
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(SimNeeds.derive(root: root).map(\.id) == ["push"])
        #expect(SimNeeds.derive(root: root + "/missing").isEmpty)
    }

    @Test func settingsEditTheDerivedNeedsAndRoundTrip() throws {
        var s = SimProjectSettings()
        #expect(s.isDefault)
        s.set("push", on: false, derived: ["push", "icloud"])
        s.set("siri", on: true, derived: ["push", "icloud"])
        s.set("icloud", on: true, derived: ["push", "icloud"])
        #expect(s.remove == ["push"] && s.add == ["siri"])
        #expect(s.needs(derived: ["push", "icloud"]) == ["icloud", "siri"])
        s.mode = .stock

        let root = try project([:])
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try s.write(root: root)
        #expect(SimProjectSettings.read(root: root) == s)
        // Unknown or bad values fall back instead of failing.
        try Data(#"{"mode":"turbo","add":["push"]}"#.utf8).write(to: URL(fileURLWithPath: SimProjectSettings.path(root: root)))
        #expect(SimProjectSettings.read(root: root) == SimProjectSettings(mode: .auto, add: ["push"]))
        // Back to the defaults removes the file.
        try SimProjectSettings().write(root: root)
        #expect(!FileManager.default.fileExists(atPath: SimProjectSettings.path(root: root)))
    }

    @Test func aWorktreeReadsItsMainCheckoutsSettings() throws {
        let main = try project([".joiner/simulator.json": Data(#"{"mode":"slim"}"#.utf8)])
        let tree = try project([".git": Data("gitdir: \(main)/.git/worktrees/feature\n".utf8)])
        defer { try? FileManager.default.removeItem(atPath: main); try? FileManager.default.removeItem(atPath: tree) }
        #expect(SimProjectSettings.mainCheckout(of: tree) == main)
        #expect(SimProjectSettings.read(root: tree).mode == .slim)
    }
}
