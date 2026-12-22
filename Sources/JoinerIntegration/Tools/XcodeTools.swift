import Foundation
import JoinerAppDev
import JoinerProtocol
import JoinerSystem

extension JoinerToolRouter {
    func resolveProject(_ a: ToolArgs, _ session: SessionID?) throws -> XcodeProjectRef {
        if let p = try a.optString("project"), !p.isEmpty {
            let path = (p as NSString).expandingTildeInPath
            if path.hasSuffix(".xcworkspace") { return .workspace(path) }
            if path.hasSuffix(".xcodeproj") { return .project(path) }
            throw ToolError("project must end in .xcodeproj or .xcworkspace.")
        }
        let root = projectRoot(session) ?? FileManager.default.currentDirectoryPath
        if let ref = Self.findXcodeProject(in: root) { return ref }
        throw ToolError("No .xcworkspace or .xcodeproj found in \(root) or its subfolders. Pass project.")
    }

    /// The root first, then one level down (ios/, apps/, a folder named after the app).
    static func findXcodeProject(in root: String) -> XcodeProjectRef? {
        let skip: Set<String> = ["node_modules", "build", "Build", "DerivedData", "Pods", "android", "dist"]
        func find(in dir: String) -> XcodeProjectRef? {
            let items = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
            if let w = items.first(where: { $0.hasSuffix(".xcworkspace") }) { return .workspace(dir + "/" + w) }
            if let p = items.first(where: { $0.hasSuffix(".xcodeproj") }) { return .project(dir + "/" + p) }
            return nil
        }
        if let ref = find(in: root) { return ref }
        let subdirs = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).sorted()
            .filter { !$0.hasPrefix(".") && !skip.contains($0) && !$0.hasSuffix(".xcodeproj") && !$0.hasSuffix(".xcworkspace") }
        let preferred = subdirs.filter { $0 == "ios" } + subdirs.filter { $0 != "ios" }
        for d in preferred {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root + "/" + d, isDirectory: &isDir), isDir.boolValue else { continue }
            if let ref = find(in: root + "/" + d) { return ref }
        }
        return nil
    }

    func xcodeSchemes(_ a: ToolArgs, _ session: SessionID?) async throws -> ToolOutput {
        let ref = try resolveProject(a, session)
        let s = try await XcodeBuild(runner: runner).list(ref)
        var lines = ["\(s.isWorkspace ? "Workspace" : "Project") \(s.name)"]
        lines.append("Schemes: " + (s.schemes.isEmpty ? "none" : s.schemes.joined(separator: ", ")))
        if !s.targets.isEmpty { lines.append("Targets: " + s.targets.joined(separator: ", ")) }
        if !s.configurations.isEmpty { lines.append("Configurations: " + s.configurations.joined(separator: ", ")) }
        return .text(lines.joined(separator: "\n"))
    }

    func xcodeBuildTool(_ a: ToolArgs, _ session: SessionID?, test: Bool) async throws -> ToolOutput {
        let ref = try resolveProject(a, session)
        let scheme = try a.string("scheme")
        let maxDiag = max(1, try a.int("maxDiagnostics", default: 50))
        var destination = try a.optString("destination")
        if let d = destination, let id = Self.destinationID(d) { try await checkHolder(id, a) }
        if destination == nil {
            if test {
                // The simulator this session holds (or the one `udid` / `device` names), never whichever
                // booted simulator sorts first: that may be another agent's.
                var pick: [String: Any] = [:]
                if let named = try a.optString("udid") ?? a.optString("device") { pick["udid"] = named; pick["force"] = a.raw["force"] }
                let udid = try await resolveUDID(ToolArgs(pick), arg: "destination", ownOnly: true)
                destination = "platform=iOS Simulator,id=\(udid)"
            } else {
                destination = "generic/platform=iOS Simulator"
            }
        }
        // A test run on a slim simulator gets what the project needs turned on first.
        var slimNote: String?
        if test, let d = destination, let id = Self.destinationID(d) {
            let refDir: String
            switch ref { case .project(let p), .workspace(let p): refDir = (p as NSString).deletingLastPathComponent }
            slimNote = await ensureSimNeeds(id, root: projectRoot(session) ?? refDir)
        }
        let config = try a.optString("configuration") ?? "Debug"
        var opts = XcodeBuild.Options(ref: ref, scheme: scheme, configuration: config, destination: destination ?? "",
                                      timeout: test ? 2700 : 2100)
        if !test, try a.bool("clean", default: false) { opts.extraArgs = ["clean"] }
        opts.extraArgs += CompilationCache.localArguments(configuration: config, existing: opts.extraArgs,
                                                          projectFolders: [Self.folder(of: ref), projectRoot(session)].compactMap { $0 })
        let verb = test ? "test" : "build"

        let ticket: HeavyJobTicket
        switch try await takeHeavySlot(kind: .xcodebuild, command: "xcodebuild \(verb) \(scheme)", session: session,
                                       args: a, tool: test ? "xcode_test" : "xcode_build") {
        case .held(let t): ticket = t
        case .notYet(let out): return out
        }
        let result: BuildResult
        do {
            if Task.isCancelled { throw CancellationError() }
            let xb = XcodeBuild(runner: runner)
            if test { result = try await xb.test(opts, onlyTesting: try a.stringArray("onlyTesting")) }
            else { result = try await xb.build(opts) }
        } catch {
            await admission.release(ticket)
            throw error
        }
        await admission.release(ticket)
        return .result(result.summary.succeeded, Self.formatBuild(result, verb: verb, maxDiagnostics: maxDiag) + (slimNote.map { "\n" + $0 } ?? ""))
    }

    private static func folder(of ref: XcodeProjectRef) -> String {
        switch ref { case .project(let p), .workspace(let p): (p as NSString).deletingLastPathComponent }
    }

    static func formatBuild(_ r: BuildResult, verb: String, maxDiagnostics: Int) -> String {
        var lines: [String] = []
        let status = r.summary.succeeded ? "SUCCEEDED" : "FAILED"
        lines.append("\(verb.uppercased()) \(status) (exit \(r.exitCode)). \(r.summary.text)")
        if let app = r.appPath { lines.append("App: \(app)") }
        let errors = r.diagnostics.filter { $0.severity == .error }
        let warnings = r.diagnostics.filter { $0.severity == .warning }
        let ordered = errors + warnings
        for d in ordered.prefix(maxDiagnostics) {
            var loc = ""
            if let f = d.file { loc = f + (d.line.map { ":\($0)" + (d.column.map { ":\($0)" } ?? "") } ?? "") + ": " }
            lines.append("\(d.severity.rawValue): \(loc)\(d.message)")
        }
        if ordered.count > maxDiagnostics {
            lines.append("... \(ordered.count - maxDiagnostics) more omitted (\(errors.count) errors, \(warnings.count) warnings in total)")
        }
        if !r.summary.succeeded && errors.isEmpty && !r.logTail.isEmpty {
            lines.append("No diagnostics parsed. Last output:\n" + r.logTail)
        }
        return lines.joined(separator: "\n")
    }
}
