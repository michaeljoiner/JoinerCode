import Foundation

/// Reads `.xcresult` bundles with `xcrun xcresulttool` (Xcode 16 and later). Every parser is defensive:
/// a field that is missing or has another type is skipped, and a document that doesn't look like what
/// we expect gives nil, so the caller falls back to scraping the text log.
public enum XCResult {
    public struct BuildInfo: Sendable, Equatable {
        public var errors: [BuildDiagnostic]
        public var warnings: [BuildDiagnostic]
        public var errorCount: Int?
        public var warningCount: Int?
    }

    public struct TestInfo: Sendable, Equatable {
        public var total: Int
        public var failed: Int
        public var failures: [BuildDiagnostic]
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    /// `xcresulttool get build-results --format json`: `errors` and `warnings` with `message`, `issueType`, `sourceURL`.
    public static func parseBuildResults(_ data: Data) -> BuildInfo? {
        guard let root = object(data), root["errors"] != nil || root["warnings"] != nil || root["errorCount"] != nil else { return nil }
        func issues(_ key: String, _ severity: DiagnosticSeverity) -> [BuildDiagnostic] {
            ((root[key] as? [Any]) ?? []).compactMap { raw in
                guard let d = raw as? [String: Any], let message = d["message"] as? String, !message.isEmpty else { return nil }
                // The line number in an xcresult URL is not reliably 1-based, so only the file is kept;
                // the text log gives the exact line when it has one.
                return BuildDiagnostic(file: (d["sourceURL"] as? String).flatMap(filePath), line: nil, column: nil,
                                       severity: severity, message: message)
            }
        }
        return BuildInfo(errors: issues("errors", .error), warnings: issues("warnings", .warning),
                         errorCount: int(root["errorCount"]), warningCount: int(root["warningCount"]))
    }

    /// `file:///a/b.swift#StartingLineNumber=3&...` to `/a/b.swift`.
    static func filePath(_ sourceURL: String) -> String? {
        let base = sourceURL.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? sourceURL
        guard let url = URL(string: base), url.isFileURL, !url.path.isEmpty else { return nil }
        return url.path
    }

    /// `xcresulttool get test-results summary --format json`: `totalTestCount`, `failedTests`, `testFailures`.
    public static func parseTestSummary(_ data: Data) -> TestInfo? {
        guard let root = object(data) else { return nil }
        let passed = int(root["passedTests"]), failed = int(root["failedTests"]), skipped = int(root["skippedTests"])
        guard let total = int(root["totalTestCount"]) ?? (passed.flatMap { p in failed.map { p + $0 + (skipped ?? 0) } }) else { return nil }
        let failures: [BuildDiagnostic] = ((root["testFailures"] as? [Any]) ?? []).compactMap { raw in
            guard let d = raw as? [String: Any] else { return nil }
            let text = (d["failureText"] as? String) ?? ""
            let name = (d["testName"] as? String) ?? (d["testIdentifierString"] as? String) ?? "test"
            return BuildDiagnostic(file: nil, line: nil, column: nil, severity: .error, message: text.isEmpty ? "\(name) failed" : "\(name): \(text)")
        }
        return TestInfo(total: total, failed: failed ?? failures.count, failures: failures)
    }

    /// Reads whatever the bundle has. Returns nil members when the tool is missing, fails or prints something unexpected.
    static func read(bundle: String, runner: any CommandRunner, tests: Bool) async -> (build: BuildInfo?, tests: TestInfo?) {
        guard FileManager.default.fileExists(atPath: bundle) else { return (nil, nil) }
        func get(_ args: [String]) async -> Data? {
            guard let r = try? await runner.run(CommandSpec("xcrun", ["xcresulttool", "get"] + args + ["--path", bundle, "--format", "json"], timeout: 120)),
                  r.exitCode == 0, !r.stdout.isEmpty else { return nil }
            return r.stdout
        }
        let build = await get(["build-results"]).flatMap(parseBuildResults)
        let test = tests ? await get(["test-results", "summary"]).flatMap(parseTestSummary) : nil
        return (build, test)
    }

    /// The .app to run, from `xcodebuild -showBuildSettings -json`: the application target (the scheme's own
    /// when several) joined from `TARGET_BUILD_DIR` and `FULL_PRODUCT_NAME`. Nil when nothing usable is there.
    public static func appPath(fromBuildSettings data: Data, scheme: String) -> String? {
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        var found: [(target: String, name: String, path: String)] = []
        for entry in list {
            guard let s = entry["buildSettings"] as? [String: Any],
                  let dir = s["TARGET_BUILD_DIR"] as? String, let full = s["FULL_PRODUCT_NAME"] as? String, full.hasSuffix(".app"),
                  (s["PRODUCT_TYPE"] as? String) == "com.apple.product-type.application" else { continue }
            found.append((entry["target"] as? String ?? "", (s["PRODUCT_NAME"] as? String) ?? "", dir + "/" + full))
        }
        return (found.first { $0.target == scheme || $0.name == scheme } ?? found.first)?.path
    }
}
