import Foundation
import CryptoKit

/// A `buildUploads` record: the upload of one .ipa, before and while App Store Connect imports it.
public struct ASCBuildUpload: Sendable, Equatable {
    public var id: String
    /// AWAITING_UPLOAD, PROCESSING, FAILED or COMPLETE.
    public var state: String
    public var errors: [String]
    public var warnings: [String]
    public var buildID: String?
    init(_ r: ASCResource) {
        id = r.id
        let st = r.attributes["state"]
        // `state` is an object ({state, errors, warnings, infos}); accept a bare string too.
        state = st?["state"]?.string ?? st?.string ?? "UNKNOWN"
        func details(_ k: String) -> [String] {
            (st?[k]?.array ?? []).compactMap { d in
                [d["code"]?.string, d["message"]?.string ?? d["description"]?.string].compactMap { $0 }.joined(separator: ": ")
            }.filter { !$0.isEmpty }
        }
        errors = details("errors"); warnings = details("warnings")
        buildID = r.relationships["build"]?["data"]?["id"]?.string
    }
}

public struct ASCAppInfo: Sendable, Equatable, Identifiable {
    public var id: String
    public var state: String?
    init(_ r: ASCResource) { id = r.id; state = r.str("state") ?? r.str("appStoreState") }
    /// Info records that can still change (not the live one).
    public var isEditable: Bool {
        guard let state else { return true }
        return !["READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "REPLACED_WITH_NEW_INFO", "REMOVED_FROM_SALE", "DEVELOPER_REMOVED_FROM_SALE"].contains(state)
    }
}

extension AppStoreConnect {
    // MARK: Apps and versions

    public func app(bundleID: String) async throws -> ASCApp? {
        try await get("/v1/apps", [("filter[bundleId]", bundleID), ("limit", "5")]).data.map(ASCApp.init).first { $0.bundleID == bundleID }
    }

    /// One page of apps; a cheap credential check.
    public func firstApps(limit: Int = 5) async throws -> [ASCApp] {
        try await get("/v1/apps", [("limit", String(limit))]).data.map(ASCApp.init)
    }

    public func typedAppInfos(appID: String) async throws -> [ASCAppInfo] { try await appInfos(appID: appID).map(ASCAppInfo.init) }

    public static let editableVersionStates: Set<String> = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED",
                                                            "INVALID_BINARY", "WAITING_FOR_REVIEW", "READY_FOR_REVIEW"]

    /// The version whose listing can change, or nil when every version is live or in review.
    public func editableVersion(appID: String, platform: String = "IOS") async throws -> ASCVersion? {
        let all = try await versions(appID: appID)
        return all.first { Self.editableVersionStates.contains($0.state) && ($0.platform.isEmpty || $0.platform == platform) }
    }

    // MARK: Build uploads (App Store Connect API build upload flow)

    public func createBuildUpload(appID: String, shortVersion: String, buildVersion: String, platform: String = "IOS") async throws -> ASCBuildUpload {
        let b = try JSONSerialization.data(withJSONObject: ["data": [
            "type": "buildUploads",
            "attributes": ["cfBundleShortVersionString": shortVersion, "cfBundleVersion": buildVersion, "platform": platform],
            "relationships": ["app": ["data": ["type": "apps", "id": appID]]],
        ] as [String: Any]], options: [.sortedKeys])
        let r = try await send("POST", url("/v1/buildUploads"), body: b)
        guard let res = try decode(r.body).data.first else { throw AppDevError.parse("no build upload returned") }
        return ASCBuildUpload(res)
    }

    public func buildUpload(id: String) async throws -> ASCBuildUpload {
        guard let r = try await get("/v1/buildUploads/\(id)", [("include", "build")]).data.first else {
            throw AppDevError.parse("build upload \(id) not found")
        }
        return ASCBuildUpload(r)
    }

    /// Reserves the .ipa, PUTs every part read from disk in chunks, then commits with the file's MD5.
    /// Returns the buildUploadFiles id.
    public func uploadBuildFile(uploadID: String, fileURL: URL) async throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let size = (attrs[.size] as? NSNumber)?.intValue, size > 0 else { throw AppDevError.invalid("\(fileURL.path) is empty") }
        let reserve = try JSONSerialization.data(withJSONObject: ["data": [
            "type": "buildUploadFiles",
            "attributes": ["fileName": fileURL.lastPathComponent, "fileSize": size, "uti": "com.apple.ipa", "assetType": "ASSET"],
            "relationships": ["buildUpload": ["data": ["type": "buildUploads", "id": uploadID]]],
        ] as [String: Any]], options: [.sortedKeys])
        let r = try await send("POST", url("/v1/buildUploadFiles"), body: reserve)
        guard let res = try decode(r.body).data.first else { throw AppDevError.parse("no build upload file returned") }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try await performUploadOperations(res.attributes["uploadOperations"]?.array ?? [], totalSize: size, concurrency: 4) { offset, length in
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: length) ?? Data()
        }
        let md5 = try Self.md5(of: fileURL)
        let commit = try JSONSerialization.data(withJSONObject: ["data": [
            "type": "buildUploadFiles", "id": res.id,
            "attributes": ["uploaded": true, "sourceFileChecksums": ["file": ["hash": md5, "algorithm": "MD5"]]],
        ] as [String: Any]], options: [.sortedKeys])
        _ = try await send("PATCH", url("/v1/buildUploadFiles/\(res.id)"), body: commit)
        return res.id
    }

    /// MD5 of a file, read 4 MB at a time.
    static func md5(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = Insecure.MD5()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Builds

    public func build(id: String) async throws -> ASCBuild {
        guard let r = try await get("/v1/builds/\(id)").data.first else { throw AppDevError.parse("build \(id) not found") }
        return ASCBuild(r)
    }

    /// Builds of an app with this build number (and marketing version, when given).
    public func builds(appID: String, buildVersion: String, shortVersion: String?) async throws -> [ASCBuild] {
        var q: [(String, String)] = [("filter[app]", appID), ("filter[version]", buildVersion), ("limit", "10")]
        if let shortVersion { q.append(("filter[preReleaseVersion.version]", shortVersion)) }
        return try await get("/v1/builds", q).data.map(ASCBuild.init)
    }

    /// Answers the export compliance question so the build doesn't sit at "Missing Compliance".
    public func setUsesNonExemptEncryption(buildID: String, _ value: Bool) async throws {
        let b = try JSONSerialization.data(withJSONObject: ["data": [
            "type": "builds", "id": buildID, "attributes": ["usesNonExemptEncryption": value],
        ] as [String: Any]], options: [.sortedKeys])
        _ = try await send("PATCH", url("/v1/builds/\(buildID)"), body: b)
    }

    /// External groups need Beta App Review before testers get the build.
    public func submitForBetaReview(buildID: String) async throws {
        _ = try await send("POST", url("/v1/betaAppReviewSubmissions"),
                           body: body("betaAppReviewSubmissions", relationships: ["build": ("builds", buildID)]))
    }
}
