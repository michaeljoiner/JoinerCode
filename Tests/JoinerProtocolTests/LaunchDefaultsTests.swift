import Testing
import Foundation
import JoinerProtocol

@Suite struct LaunchDefaultsTests {
    private func resolve(_ role: SessionRole = .worker, harness: HarnessID = "claude", model: String? = nil, effort: String? = nil,
                         project: HarnessLaunchDefaults? = nil, global: HarnessLaunchDefaults? = nil) -> ResolvedLaunchChoice {
        LaunchDefaultsResolver.resolve(harness: harness, role: role, explicitModel: model, explicitEffort: effort,
                                       project: project, global: global)
    }

    @Test func builtInDefaultsPerRole() {
        #expect(resolve(.worker) == ResolvedLaunchChoice(model: "opus", effort: "medium", compactWindow: 250_000, scoutModel: "sonnet"))
        #expect(resolve(.coordinator) == ResolvedLaunchChoice(model: "opus", effort: "low", compactWindow: 150_000, scoutModel: "sonnet"))
        // Other harnesses have no built-in choices: nothing is passed.
        #expect(resolve(harness: "codex") == ResolvedLaunchChoice())
    }

    @Test func explicitThenProjectThenGlobalThenBuiltIn() {
        let global = HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "sonnet", effort: "low", compactWindow: 300_000),
                                           scoutModel: "haiku")
        let project = HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "fable"))
        // Global over built-in.
        #expect(resolve(global: global) == ResolvedLaunchChoice(model: "sonnet", effort: "low", compactWindow: 300_000, scoutModel: "haiku"))
        // Project over global, field by field.
        #expect(resolve(project: project, global: global).model == "fable")
        #expect(resolve(project: project, global: global).effort == "low")
        // Explicit over everything.
        let r = resolve(model: "haiku", effort: "max", project: project, global: global)
        #expect(r.model == "haiku" && r.effort == "max")
        // A role's defaults don't leak into the other role.
        #expect(resolve(.coordinator, project: project, global: global).model == "opus")
    }

    @Test func harnessDefaultStopsInheritance() {
        let project = HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "", effort: "", compactWindow: 0), scoutModel: "")
        #expect(resolve(project: project) == ResolvedLaunchChoice())
        // An explicit empty choice is the harness default too.
        #expect(resolve(model: "", effort: "").model == nil)
        #expect(resolve(model: "", effort: "").effort == nil)
    }

    @Test func outOfRangeWindowsAndBadModelsPassNothing() {
        let bad = HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "--danger", compactWindow: 50_000), scoutModel: "a b")
        let r = resolve(project: bad)
        #expect(r.model == nil && r.compactWindow == nil && r.scoutModel == nil)
    }

    @Test func validation() {
        let levels = ["low", "medium", "high"]
        #expect(HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "opus", effort: "low", compactWindow: 200_000)).problem(effortLevels: levels) == nil)
        #expect(HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "", effort: "", compactWindow: 0)).problem(effortLevels: levels) == nil)
        #expect(HarnessLaunchDefaults(worker: RoleLaunchDefaults(effort: "max")).problem(effortLevels: levels) != nil)
        #expect(HarnessLaunchDefaults(coordinator: RoleLaunchDefaults(compactWindow: 2_000_000)).problem(effortLevels: levels) != nil)
        #expect(HarnessLaunchDefaults(scoutModel: "-x").problem(effortLevels: levels) != nil)
    }

    @Test func spawnModelCharacterSet() {
        for ok in ["opus", "sonnet", "claude-fable-5[1m]", "openai/gpt-6", "gpt-5.1:high"] { #expect(SpawnRequest.isValidModel(ok), "\(ok)") }
        for bad in ["", "-m", "a b", "x;rm", "$(x)", "é", String(repeating: "a", count: 65)] {
            #expect(!SpawnRequest.isValidModel(bad), "\(bad)")
        }
    }

    @Test func oldStateWithoutTheNewFieldsDecodes() throws {
        let project = ##"{"id":"p","name":"P","kind":"other","rootPath":"/tmp","colorHex":"#fff","defaultAccounts":{},"defaultTools":[],"createdAt":"2026-01-01T00:00:00Z","lastActiveAt":"2026-01-01T00:00:00Z"}"##
        #expect(try JoinerWire.decoder.decode(Project.self, from: Data(project.utf8)).launchDefaults == nil)
        let info = ##"{"id":"claude","displayName":"Claude Code","glyph":"C","colorHex":"#fff","installed":true,"statusStrategy":"hooks","supportsAccounts":true}"##
        #expect(try JoinerWire.decoder.decode(HarnessInfo.self, from: Data(info.utf8)).launchDefaults == nil)
        let spawn = #"{"harnessID":"claude","title":"t","prompt":"p","useWorktree":true}"#
        let s = try JoinerWire.decoder.decode(SpawnRequest.self, from: Data(spawn.utf8))
        #expect(s.model == nil && s.effort == nil)
    }

    @Test func newFieldsRoundTrip() throws {
        var p = Project(name: "P", kind: .other, rootPath: "/tmp")
        p.launchDefaults = ["claude": HarnessLaunchDefaults(worker: RoleLaunchDefaults(model: "sonnet", compactWindow: 0), scoutModel: "")]
        let back = try JoinerWire.decoder.decode(Project.self, from: JoinerWire.encoder.encode(p))
        #expect(back.launchDefaults == p.launchDefaults)
        let c = Command.setHarnessLaunchDefaults(id: "claude", defaults: HarnessLaunchDefaults(scoutModel: "haiku"))
        let line = try JoinerWire.line(CommandEnvelope(command: c))
        guard case .setHarnessLaunchDefaults(let id, let d)? = try? JoinerWire.decoder.decode(CommandEnvelope.self, from: line).command
        else { Issue.record("did not decode"); return }
        #expect(id == "claude" && d?.scoutModel == "haiku")
        let spawn = SpawnRequest(harnessID: "claude", title: "t", prompt: "p", model: "fable", effort: "high")
        #expect(try JoinerWire.decoder.decode(SpawnRequest.self, from: JoinerWire.encoder.encode(spawn)) == spawn)
    }
}
