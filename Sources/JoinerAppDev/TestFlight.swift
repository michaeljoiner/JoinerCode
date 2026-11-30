import Foundation

// Archive, export, upload and TestFlight distribution.
//
// Upload path (checked 2026-10-29): Xcode 26 and 27 still export with
// `xcodebuild -exportArchive` and method `app-store-connect` (the old `app-store` name is deprecated).
// The .ipa then goes up through the App Store Connect API build upload flow (POST /v1/buildUploads,
// POST /v1/buildUploadFiles with upload operations, PATCH to commit with an MD5 checksum), using the
// same API key as everything else, so no Xcode account or altool is needed. `destination: upload`
// in ExportOptions is the alternative when the caller wants xcodebuild to upload by itself.

// MARK: Export options

public struct ExportOptions: Sendable, Equatable {
    public enum Destination: String, Sendable { case export, upload }
    public var method: String = "app-store-connect"
    public var destination: Destination = .export
    public var teamID: String?
    public var signingStyle: String = "automatic"
    public var uploadSymbols: Bool = true
    public var manageAppVersionAndBuildNumber: Bool = false
    /// Builds that can only go to internal testers.
    public var testFlightInternalTestingOnly: Bool = false
    public init(destination: Destination = .export, teamID: String? = nil, testFlightInternalTestingOnly: Bool = false) {
        self.destination = destination; self.teamID = teamID; self.testFlightInternalTestingOnly = testFlightInternalTestingOnly
    }

    public var dictionary: [String: Any] {
        var d: [String: Any] = ["method": method, "destination": destination.rawValue, "signingStyle": signingStyle,
                                "uploadSymbols": uploadSymbols, "manageAppVersionAndBuildNumber": manageAppVersionAndBuildNumber,
                                "stripSwiftSymbols": true]
        if let teamID, !teamID.isEmpty { d["teamID"] = teamID }
        if testFlightInternalTestingOnly { d["testFlightInternalTestingOnly"] = true }
        return d
    }

    public func plistData() throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
    }

    public func write(to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try plistData().write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

// MARK: Archive

/// What an .xcarchive's Info.plist says about the app inside.
public struct ArchiveInfo: Sendable, Equatable {
    public var bundleID: String
    public var shortVersion: String
    public var buildVersion: String
    public var schemeName: String?
    public var teamID: String?

    public init(bundleID: String, shortVersion: String, buildVersion: String, schemeName: String? = nil, teamID: String? = nil) {
        self.bundleID = bundleID; self.shortVersion = shortVersion; self.buildVersion = buildVersion
        self.schemeName = schemeName; self.teamID = teamID
    }

    public static func read(archivePath: String) throws -> ArchiveInfo {
        guard let data = FileManager.default.contents(atPath: archivePath + "/Info.plist") else {
            throw AppDevError.invalid("No Info.plist in \(archivePath). Is it an .xcarchive?")
        }
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> ArchiveInfo {
        guard let p = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let app = p["ApplicationProperties"] as? [String: Any] else {
            throw AppDevError.parse("archive Info.plist has no ApplicationProperties")
        }
        guard let bundle = app["CFBundleIdentifier"] as? String, let short = app["CFBundleShortVersionString"] as? String,
              let build = app["CFBundleVersion"] as? String else {
            throw AppDevError.parse("archive Info.plist is missing the bundle id or version")
        }
        return ArchiveInfo(bundleID: bundle, shortVersion: short, buildVersion: build,
                           schemeName: p["SchemeName"] as? String, teamID: app["Team"] as? String)
    }
}

/// App Store Connect API key as xcodebuild wants it for cloud signing (`-allowProvisioningUpdates`).
public struct XcodeAuthKey: Sendable, Equatable {
    public var keyPath: String
    public var keyID: String
    public var issuerID: String?
    public init(keyPath: String, keyID: String, issuerID: String?) { self.keyPath = keyPath; self.keyID = keyID; self.issuerID = issuerID }
    public var arguments: [String] {
        var a = ["-allowProvisioningUpdates", "-authenticationKeyPath", keyPath, "-authenticationKeyID", keyID]
        if let issuerID { a += ["-authenticationKeyIssuerID", issuerID] }
        return a
    }

    /// Writes the key to a private temporary file for one xcodebuild run. Call `remove` when done.
    public static func temporary(_ c: ASCCredentials) throws -> XcodeAuthKey {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("joiner-asc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("AuthKey_\(c.keyID).p8")
        try Data(c.privateKeyPEM.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return XcodeAuthKey(keyPath: file.path, keyID: c.keyID, issuerID: c.issuerID)
    }

    public func remove() { try? FileManager.default.removeItem(atPath: (keyPath as NSString).deletingLastPathComponent) }
}

extension XcodeBuild {
    /// Release archive for a generic iOS device. Signing comes from the project; with `auth`, Xcode may
    /// create or refresh profiles through the API key.
    public func archiveForDistribution(ref: XcodeProjectRef, scheme: String, configuration: String = "Release", archivePath: String,
                                       auth: XcodeAuthKey?, timeout: TimeInterval = 3600) async throws -> BuildResult {
        var o = Options(ref: ref, scheme: scheme, configuration: configuration, destination: "generic/platform=iOS", timeout: timeout)
        o.extraArgs = auth?.arguments ?? []
        return try await archive(o, archivePath: archivePath, allowArchive: true)
    }

    /// `xcodebuild -exportArchive`. With `destination: upload` in the options, xcodebuild uploads too.
    public func export(archivePath: String, exportPath: String, optionsPlist: String, auth: XcodeAuthKey?, timeout: TimeInterval = 1800) async throws -> BuildResult {
        let args = ["-exportArchive", "-archivePath", archivePath, "-exportPath", exportPath, "-exportOptionsPlist", optionsPlist] + (auth?.arguments ?? [])
        let r = try await runner.run(CommandSpec("xcodebuild", args, timeout: timeout))
        if r.timedOut { throw AppDevError.timedOut(command: "xcodebuild -exportArchive") }
        let text = r.out + "\n" + r.err
        var parsed = XcodeOutputParser.parse(text)
        if text.contains("** EXPORT SUCCEEDED **") { parsed.buildSucceeded = true }
        if text.contains("** EXPORT FAILED **") { parsed.buildFailed = true }
        return BuildResult(exitCode: r.exitCode, diagnostics: parsed.diagnostics,
                           summary: XcodeOutputParser.summarize(parsed, exitCode: r.exitCode, text: text),
                           appPath: Self.findIPA(exportPath: exportPath), derivedDataPath: "", logTail: Self.tail(text))
    }

    public static func findIPA(exportPath: String) -> String? {
        let items = ((try? FileManager.default.contentsOfDirectory(atPath: exportPath)) ?? []).filter { $0.hasSuffix(".ipa") }.sorted()
        return items.first.map { exportPath + "/" + $0 }
    }
}

// MARK: Processing

/// One step of the TestFlight pipeline, as shown to agents and the app.
public enum TestFlightPhase: String, Sendable, Codable {
    case queued, archiving, exporting, uploading, processing, distributing, done, failed
    public var isFinished: Bool { self == .done || self == .failed }
}

public struct ProcessingOutcome: Sendable, Equatable {
    public var build: ASCBuild?
    public var state: String
    public var message: String
    public var ok: Bool { build?.isProcessed == true }
}

/// Waits for an uploaded build to finish processing, checking with growing gaps (20 s up to 5 min)
/// rather than a tight loop. Usually takes 5 to 30 minutes.
public struct BuildProcessingWatcher: Sendable {
    public var delays: [Double] = [20, 30, 45, 60, 90, 120, 180, 300]
    public var deadline: TimeInterval = 90 * 60
    /// Consecutive failed polls before giving up with the last error.
    public var maxConsecutiveFailures = 3
    static let benign404Polls = 3
    let asc: AppStoreConnect
    let sleep: @Sendable (Double) async -> Void
    let clock: @Sendable () -> Date

    public init(asc: AppStoreConnect, sleep: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) },
                clock: @escaping @Sendable () -> Date = { .now }) {
        self.asc = asc; self.sleep = sleep; self.clock = clock
    }

    static func is404(_ e: Error) -> Bool {
        switch e as? AppDevError {
        case let .asc(status, _)?, let .http(status, _)?: return status == 404
        default: return false
        }
    }

    public func delay(attempt: Int) -> Double { delays.isEmpty ? 60 : delays[min(attempt, delays.count - 1)] }

    public func wait(appID: String, uploadID: String?, buildVersion: String, shortVersion: String?,
                     progress: @Sendable (String) -> Void = { _ in }) async throws -> ProcessingOutcome {
        let start = clock()
        var attempt = 0
        var buildID: String?
        var lastState = ""
        var failures = 0
        var lastError: Error?
        while true {
            try Task.checkCancellation()
            // A round fails when a call threw and nothing in it succeeded. 404 right after the commit is
            // normal for the first few polls; anything else (revoked key, expired token, offline) counts.
            var succeeded = false, threw: Error?
            func note(_ e: Error) {
                if attempt < Self.benign404Polls, Self.is404(e) { return }
                threw = e
            }
            if buildID == nil, let uploadID {
                do {
                    let u = try await asc.buildUpload(id: uploadID)
                    succeeded = true
                    if u.state == "FAILED" {
                        return ProcessingOutcome(build: nil, state: "FAILED", message: "App Store Connect rejected the upload: " + (u.errors.isEmpty ? "no reason given" : u.errors.joined(separator: "; ")))
                    }
                    buildID = u.buildID
                    if u.state != lastState { lastState = u.state; progress("Upload \(u.state.lowercased())") }
                } catch is CancellationError { throw CancellationError() }
                catch { note(error) }
            }
            var foundID = buildID
            if foundID == nil {
                do { foundID = try await asc.builds(appID: appID, buildVersion: buildVersion, shortVersion: shortVersion).first?.id; succeeded = true }
                catch is CancellationError { throw CancellationError() }
                catch { note(error) }
            }
            if let id = foundID {
                buildID = id
                do {
                    let b = try await asc.build(id: id)
                    succeeded = true
                    if b.processingState != lastState { lastState = b.processingState; progress("Build \(b.version): \(b.processingState.lowercased())") }
                    switch b.processingState {
                    case "VALID": return ProcessingOutcome(build: b, state: b.processingState, message: "Build \(b.version) finished processing.")
                    case "FAILED", "INVALID":
                        return ProcessingOutcome(build: b, state: b.processingState, message: "Build \(b.version) is \(b.processingState). Check the email from App Store Connect for the reason.")
                    default: break
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { note(error) }
            }
            if let e = threw, !succeeded { failures += 1; lastError = e } else if succeeded { failures = 0 }
            if failures >= maxConsecutiveFailures, let e = lastError {
                return ProcessingOutcome(build: nil, state: "ERROR",
                                         message: "Stopped checking after \(failures) failed requests in a row. Last error: \(e). Fix that, then check asc_builds.")
            }
            if clock().timeIntervalSince(start) > deadline {
                return ProcessingOutcome(build: nil, state: lastState.isEmpty ? "UNKNOWN" : lastState,
                                         message: "Still processing after \(Int(deadline / 60)) minutes. Check asc_builds later.")
            }
            await sleep(delay(attempt: attempt))
            attempt += 1
        }
    }
}

// MARK: Distribution

public struct DistributionResult: Sendable, Equatable {
    public var lines: [String]
    public var failures: [String]
}

public enum TestFlightDistributor {
    /// Answers export compliance, sets What to Test, adds the build to each group by name and submits
    /// for Beta App Review when an external group is among them.
    public static func distribute(asc: AppStoreConnect, appID: String, buildID: String, groups: [String], whatToTest: String?,
                                  locale: String = "en-US", usesNonExemptEncryption: Bool? = false) async -> DistributionResult {
        var lines: [String] = [], failures: [String] = []
        if let enc = usesNonExemptEncryption {
            do { try await asc.setUsesNonExemptEncryption(buildID: buildID, enc); lines.append("Export compliance: uses non-exempt encryption \(enc ? "yes" : "no").") }
            catch { lines.append("Export compliance not set (\(error)). It may already be set in Info.plist (ITSAppUsesNonExemptEncryption).") }
        }
        if let w = whatToTest, !w.isEmpty {
            do { try await asc.setWhatToTest(buildID: buildID, locale: locale, text: w); lines.append("What to Test set for \(locale).") }
            catch { failures.append("What to Test: \(error)") }
        }
        guard !groups.isEmpty else { return DistributionResult(lines: lines, failures: failures) }
        let all: [ASCBetaGroup]
        do { all = try await asc.betaGroups(appID: appID) } catch {
            failures.append("Could not read beta groups: \(error)"); return DistributionResult(lines: lines, failures: failures)
        }
        var external = false
        for name in groups {
            guard let g = all.first(where: { $0.name.lowercased() == name.lowercased() }) else {
                failures.append("No beta group named '\(name)'. Groups: " + all.map(\.name).joined(separator: ", ")); continue
            }
            do { try await asc.addBuild(buildID, toGroup: g.id); lines.append("Added to '\(g.name)'" + (g.isInternal ? " (internal)." : " (external).")) }
            catch { failures.append("Group '\(g.name)': \(error)") }
            if !g.isInternal { external = true }
        }
        if external {
            do { try await asc.submitForBetaReview(buildID: buildID); lines.append("Submitted for Beta App Review (external testers get it after approval).") }
            catch { lines.append("Beta App Review submission skipped: \(error)") }
        }
        return DistributionResult(lines: lines, failures: failures)
    }
}
