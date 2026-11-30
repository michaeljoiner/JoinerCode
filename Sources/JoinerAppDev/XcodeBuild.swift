import Foundation

public enum DiagnosticSeverity: String, Sendable, Codable, Comparable {
    case note, warning, error
    private var rank: Int { switch self { case .note: 0; case .warning: 1; case .error: 2 } }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

public struct BuildDiagnostic: Sendable, Equatable, Codable, Hashable {
    public var file: String?
    public var line: Int?
    public var column: Int?
    public var severity: DiagnosticSeverity
    public var message: String
}

public struct BuildSummary: Sendable, Equatable, Codable {
    public var succeeded: Bool
    public var errorCount: Int
    public var warningCount: Int
    public var testsExecuted: Int?
    public var testsFailed: Int?
    public var text: String
}

public struct XcodeSchemes: Sendable, Equatable {
    public var name: String
    public var isWorkspace: Bool
    public var schemes: [String]
    public var targets: [String]
    public var configurations: [String]
}

public struct XcodeDestination: Sendable, Equatable {
    public var platform: String
    public var arch: String?
    public var id: String?
    public var os: String?
    public var name: String?
    public var isSimulator: Bool { platform.contains("Simulator") }
    public var isPlaceholder: Bool { id?.contains("placeholder") == true }
}

public enum XcodeProjectRef: Sendable, Equatable {
    case project(String)
    case workspace(String)
    var args: [String] {
        switch self { case let .project(p): ["-project", p]; case let .workspace(w): ["-workspace", w] }
    }
    var path: String { switch self { case let .project(p), let .workspace(p): p } }
    /// The directory that owns the project; `build/` lives here.
    var rootDirectory: String { (path as NSString).deletingLastPathComponent.isEmpty ? "." : (path as NSString).deletingLastPathComponent }
}

public struct BuildResult: Sendable, Equatable {
    public var exitCode: Int32
    public var diagnostics: [BuildDiagnostic]
    public var summary: BuildSummary
    public var appPath: String?
    public var derivedDataPath: String
    public var logTail: String
}

public struct XcodeBuild: Sendable {
    public let runner: any CommandRunner
    public init(runner: any CommandRunner = ProcessRunner()) { self.runner = runner }

    // MARK: Discovery

    public func list(_ ref: XcodeProjectRef) async throws -> XcodeSchemes {
        let r = try await runner.runChecked(CommandSpec("xcodebuild", ["-list", "-json"] + ref.args, timeout: 120))
        return try Self.parseList(r.stdout)
    }

    public static func parseList(_ data: Data) throws -> XcodeSchemes {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AppDevError.parse("xcodebuild -list -json") }
        let isWS = root["workspace"] != nil
        guard let d = (root["workspace"] ?? root["project"]) as? [String: Any] else { throw AppDevError.parse("xcodebuild -list: no project or workspace") }
        return XcodeSchemes(name: d["name"] as? String ?? "", isWorkspace: isWS, schemes: d["schemes"] as? [String] ?? [],
                            targets: d["targets"] as? [String] ?? [], configurations: d["configurations"] as? [String] ?? [])
    }

    public func destinations(_ ref: XcodeProjectRef, scheme: String) async throws -> [XcodeDestination] {
        let r = try await runner.runChecked(CommandSpec("xcodebuild", ["-showdestinations", "-scheme", scheme] + ref.args, timeout: 120))
        return Self.parseDestinations(r.out)
    }

    /// Lines like `{ platform:iOS Simulator, arch:arm64, id:ABC, OS:27.0, name:iPhone 18 Pro }`.
    public static func parseDestinations(_ text: String) -> [XcodeDestination] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let l = line.trimmingCharacters(in: .whitespaces)
            guard l.hasPrefix("{"), l.hasSuffix("}"), l.contains("platform:") else { return nil }
            let inner = l.dropFirst().dropLast()
            var f: [String: String] = [:]
            // Split on ", key:" boundaries so names containing commas survive.
            var parts: [String] = []
            var cur = ""
            for piece in inner.components(separatedBy: ", ").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if let c = piece.firstIndex(of: ":"), !piece[piece.startIndex..<c].contains(" "), ["platform","arch","id","OS","name","variant","error"].contains(String(piece[piece.startIndex..<c])) {
                    if !cur.isEmpty { parts.append(cur) }
                    cur = piece
                } else { cur += ", " + piece }
            }
            if !cur.isEmpty { parts.append(cur) }
            for p in parts {
                guard let c = p.firstIndex(of: ":") else { continue }
                f[p[p.startIndex..<c].trimmingCharacters(in: .whitespaces)] = p[p.index(after: c)...].trimmingCharacters(in: .whitespaces)
            }
            guard let platform = f["platform"] else { return nil }
            return XcodeDestination(platform: platform, arch: f["arch"], id: f["id"], os: f["OS"], name: f["name"])
        }
    }

    // MARK: Build and test

    public struct Options: Sendable {
        public var ref: XcodeProjectRef
        public var scheme: String
        public var configuration: String = "Debug"
        /// Simulator udid, or a full destination string such as "generic/platform=iOS Simulator".
        public var destination: String
        public var derivedDataPath: String?
        public var extraArgs: [String] = []
        public var timeout: TimeInterval = 1800
        public init(ref: XcodeProjectRef, scheme: String, configuration: String = "Debug", destination: String,
                    derivedDataPath: String? = nil, extraArgs: [String] = [], timeout: TimeInterval = 1800) {
            self.ref = ref; self.scheme = scheme; self.configuration = configuration; self.destination = destination
            self.derivedDataPath = derivedDataPath; self.extraArgs = extraArgs; self.timeout = timeout
        }
        var destinationArg: String {
            destination.contains("=") || destination.hasPrefix("generic/") ? destination : "platform=iOS Simulator,id=\(destination)"
        }
        var resolvedDerivedData: String { derivedDataPath ?? ref.rootDirectory + "/build/DerivedData" }
    }

    func baseArgs(_ o: Options) -> [String] {
        o.ref.args + ["-scheme", o.scheme, "-configuration", o.configuration, "-destination", o.destinationArg,
                      "-derivedDataPath", o.resolvedDerivedData] + o.extraArgs
    }

    public func build(_ o: Options) async throws -> BuildResult {
        try await execute(baseArgs(o) + ["build"], o)
    }

    /// `resultBundlePath` keeps the .xcresult where the caller can open it; without one a temporary
    /// bundle is used and removed after it has been read.
    public func test(_ o: Options, onlyTesting: [String] = [], resultBundlePath: String? = nil) async throws -> BuildResult {
        var a = baseArgs(o)
        for t in onlyTesting { a += ["-only-testing:" + t] }
        return try await execute(a + ["test"], o, resultBundle: resultBundlePath, readTests: true)
    }

    /// Archive is opt-in: heavy and disk hungry. Throws unless `allowArchive` is true.
    public func archive(_ o: Options, archivePath: String, allowArchive: Bool) async throws -> BuildResult {
        guard allowArchive else { throw AppDevError.invalid("archive requires allowArchive: true (explicit opt-in)") }
        return try await execute(baseArgs(o) + ["-archivePath", archivePath, "archive"], o)
    }

    public func exportArchive(archivePath: String, exportPath: String, exportOptionsPlist: String, allowArchive: Bool) async throws -> BuildResult {
        guard allowArchive else { throw AppDevError.invalid("export requires allowArchive: true (explicit opt-in)") }
        let r = try await runner.run(CommandSpec("xcodebuild", ["-exportArchive", "-archivePath", archivePath, "-exportPath", exportPath,
                                                                 "-exportOptionsPlist", exportOptionsPlist], timeout: 1800))
        let parsed = XcodeOutputParser.parse(r.out + "\n" + r.err)
        return BuildResult(exitCode: r.exitCode, diagnostics: parsed.diagnostics,
                           summary: XcodeOutputParser.summarize(parsed, exitCode: r.exitCode, text: r.out + r.err),
                           appPath: nil, derivedDataPath: "", logTail: Self.tail(r.out + r.err))
    }

    func execute(_ args: [String], _ o: Options, resultBundle: String? = nil, readTests: Bool = false) async throws -> BuildResult {
        // Always write a result bundle: it is read for structured issues and test counts, and the text
        // log stays the fallback when xcresulttool or the bundle isn't there.
        let temp = resultBundle == nil ? Self.makeTempBundleDir() : nil
        let bundle = resultBundle ?? temp.map { $0 + "/Result.xcresult" }
        defer { if let temp { try? FileManager.default.removeItem(atPath: temp) } }
        var full = args
        if let bundle, !args.contains("-resultBundlePath") {
            // xcodebuild refuses to overwrite an existing bundle.
            if resultBundle != nil { try? FileManager.default.removeItem(atPath: bundle) }
            // Before the action, which stays the last argument.
            full.insert(contentsOf: ["-resultBundlePath", bundle], at: max(0, full.count - 1))
        }
        let r = try await runner.run(CommandSpec("xcodebuild", full, timeout: o.timeout))
        if r.timedOut { throw AppDevError.timedOut(command: "xcodebuild") }
        let text = r.out + "\n" + r.err
        var parsed = XcodeOutputParser.parse(text)
        if let bundle {
            let x = await XCResult.read(bundle: bundle, runner: runner, tests: readTests)
            Self.merge(&parsed, build: x.build, tests: x.tests)
        }
        let dd = o.resolvedDerivedData
        let app = r.exitCode == 0 ? await findBuiltApp(o, derivedData: dd) : nil
        return BuildResult(exitCode: r.exitCode, diagnostics: parsed.diagnostics,
                           summary: XcodeOutputParser.summarize(parsed, exitCode: r.exitCode, text: text),
                           appPath: app, derivedDataPath: dd, logTail: Self.tail(text))
    }

    static func makeTempBundleDir() -> String? {
        let dir = FileManager.default.temporaryDirectory.appending(path: "joiner-xcresult-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
        return dir.path
    }

    /// Adds what the result bundle knows to what the log scrape found. Log diagnostics keep their exact
    /// line numbers; bundle issues are added when the log had nothing with the same message.
    static func merge(_ p: inout XcodeOutputParser.Parsed, build: XCResult.BuildInfo?, tests: XCResult.TestInfo?) {
        func add(_ d: BuildDiagnostic) {
            if !p.diagnostics.contains(where: { $0.message == d.message || $0.message.hasSuffix(d.message) }) { p.diagnostics.append(d) }
        }
        if let build { (build.errors + build.warnings).forEach(add) }
        if let tests {
            tests.failures.forEach(add)
            p.testsExecuted = tests.total
            p.testsFailed = tests.failed
        }
    }

    /// The built app: from the build settings when the products folder exists (right for any platform
    /// and for several app targets), else the products-folder scan.
    func findBuiltApp(_ o: Options, derivedData dd: String) async -> String? {
        guard FileManager.default.fileExists(atPath: dd + "/Build/Products") else { return nil }
        var a = o.ref.args + ["-scheme", o.scheme, "-configuration", o.configuration, "-destination", o.destinationArg,
                              "-derivedDataPath", dd]
        a += o.extraArgs.filter { $0.hasPrefix("-") || $0.contains("=") }
        a += ["-showBuildSettings", "-json"]
        if let r = try? await runner.run(CommandSpec("xcodebuild", a, timeout: 120)), r.exitCode == 0,
           let path = XCResult.appPath(fromBuildSettings: r.stdout, scheme: o.scheme),
           FileManager.default.fileExists(atPath: path) { return path }
        return Self.findApp(derivedData: dd, configuration: o.configuration, scheme: o.scheme)
    }

    static func tail(_ s: String, lines: Int = 40) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }

    /// Fallback scan of Build/Products/<config>-*: the .app named after the scheme, else the first one
    /// (preferring the iphonesimulator folder, which is what the default destination builds).
    public static func findApp(derivedData: String, configuration: String, scheme: String) -> String? {
        let products = derivedData + "/Build/Products"
        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: products)) ?? [])
            .filter { $0 == configuration || $0.hasPrefix(configuration + "-") }
            .sorted { a, b in
                let sim = configuration + "-iphonesimulator"
                return (a == sim ? 0 : 1, a) < (b == sim ? 0 : 1, b)
            }
        for f in folders {
            let dir = products + "/" + f
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            let apps = items.filter { $0.hasSuffix(".app") }.sorted()
            if let pick = apps.first(where: { $0 == scheme + ".app" }) ?? apps.first { return dir + "/" + pick }
        }
        return nil
    }
}

// MARK: Output parser

public enum XcodeOutputParser {
    public struct Parsed: Sendable, Equatable {
        public var diagnostics: [BuildDiagnostic]
        public var buildFailed: Bool
        public var buildSucceeded: Bool
        public var testsExecuted: Int?
        public var testsFailed: Int?
    }

    // /path/File.swift:12:34: error: message
    private static let located = try! NSRegularExpression(pattern: #"^(.+?):(\d+)(?::(\d+))?: (error|warning|note|fatal error): (.*)$"#)
    // error: message  (no location)
    private static let bare = try! NSRegularExpression(pattern: #"^(?:(?:xcodebuild|clang|ld|swiftc?)\S*: )?(error|warning|fatal error): (.*)$"#)
    // ld: symbol(s) not found
    private static let linker = try! NSRegularExpression(pattern: #"^(ld: .*)$"#)
    // Swift Testing: ✘ Test foo() recorded an issue at File.swift:10:5: message
    private static let stIssue = try! NSRegularExpression(pattern: #"Test (.+?) recorded an issue at (.+?):(\d+):(\d+): (.*)$"#)
    private static let executed = try! NSRegularExpression(pattern: #"Executed (\d+) tests?, with (\d+) failures?"#)
    // Swift Testing: ✔ Test run with 12 tests in 3 suites passed after 0.5 seconds.
    private static let stRun = try! NSRegularExpression(pattern: #"^[✔✘✗] Test run with (\d+) tests?"#)
    // Swift Testing: ✘ Test saves() failed after 0.001 seconds with 1 issue.
    private static let stFailedTest = try! NSRegularExpression(pattern: #"^[✘✗] Test (?!run with).+ failed after "#)

    private static func groups(_ re: NSRegularExpression, _ s: String) -> [String?]? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (1..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    private static func sev(_ s: String) -> DiagnosticSeverity {
        switch s { case "warning": .warning; case "note": .note; default: .error }
    }

    public static func parse(_ text: String) -> Parsed {
        var out: [BuildDiagnostic] = []
        var seen = Set<BuildDiagnostic>()
        var failed = false, succeeded = false
        var executedMax: (Int, Int)?
        var swiftTesting: (total: Int, failed: Int)?
        func add(_ d: BuildDiagnostic) { if seen.insert(d).inserted { out.append(d) } }

        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.contains("** BUILD FAILED **") || line.contains("** TEST FAILED **") || line.contains("** ARCHIVE FAILED **") { failed = true; continue }
            if line.contains("** BUILD SUCCEEDED **") || line.contains("** TEST SUCCEEDED **") || line.contains("** ARCHIVE SUCCEEDED **") { succeeded = true; continue }
            if let g = groups(stRun, line), let n = g[0].flatMap(Int.init) {
                swiftTesting = (n, swiftTesting?.failed ?? 0); continue
            }
            if groups(stFailedTest, line) != nil {
                swiftTesting = (swiftTesting?.total ?? 0, (swiftTesting?.failed ?? 0) + 1)
                continue
            }
            if let g = groups(executed, line), let a = g[0].flatMap(Int.init), let b = g[1].flatMap(Int.init) {
                // The last "Executed" line is the grand total; keep the largest count seen.
                if executedMax == nil || a >= executedMax!.0 { executedMax = (a, b) }
                continue
            }
            if let g = groups(stIssue, line), let msg = g[4] {
                add(BuildDiagnostic(file: g[1], line: g[2].flatMap(Int.init), column: g[3].flatMap(Int.init),
                                    severity: .error, message: "\(g[0] ?? "test"): \(msg)"))
                continue
            }
            if let g = groups(located, line), let file = g[0], file.hasPrefix("/") || file.contains("."), let msg = g[4] {
                add(BuildDiagnostic(file: file, line: g[1].flatMap(Int.init), column: g[2].flatMap(Int.init),
                                    severity: sev(g[3] ?? "error"), message: msg))
                continue
            }
            if let g = groups(bare, line), let msg = g[1] {
                add(BuildDiagnostic(file: nil, line: nil, column: nil, severity: sev(g[0] ?? "error"), message: msg)); continue
            }
            if let g = groups(linker, line), let msg = g[0], msg.contains("not found") || msg.contains("error") || msg.contains("duplicate") {
                add(BuildDiagnostic(file: nil, line: nil, column: nil, severity: .error, message: msg))
            }
        }
        // XCTest and Swift Testing report separately; a project can use both.
        let total = (executedMax?.0 ?? 0) + (swiftTesting?.total ?? 0)
        let failedTests = (executedMax?.1 ?? 0) + (swiftTesting?.failed ?? 0)
        let any = executedMax != nil || swiftTesting != nil
        return Parsed(diagnostics: out, buildFailed: failed, buildSucceeded: succeeded,
                      testsExecuted: any ? total : nil, testsFailed: any ? failedTests : nil)
    }

    public static func summarize(_ p: Parsed, exitCode: Int32, text: String) -> BuildSummary {
        let errors = p.diagnostics.filter { $0.severity == .error }
        let warns = p.diagnostics.filter { $0.severity == .warning }
        let ok = exitCode == 0 && !p.buildFailed
        var s = ok ? "Succeeded" : "Failed"
        s += " with \(errors.count) error\(errors.count == 1 ? "" : "s") and \(warns.count) warning\(warns.count == 1 ? "" : "s")"
        if let n = p.testsExecuted { s += "; \(n) tests, \(p.testsFailed ?? 0) failed" }
        if let first = errors.first {
            let loc = first.file.map { ($0 as NSString).lastPathComponent + (first.line.map { ":\($0)" } ?? "") + " " } ?? ""
            s += ". First error: \(loc)\(first.message)"
        }
        return BuildSummary(succeeded: ok, errorCount: errors.count, warningCount: warns.count,
                            testsExecuted: p.testsExecuted, testsFailed: p.testsFailed, text: s)
    }
}
