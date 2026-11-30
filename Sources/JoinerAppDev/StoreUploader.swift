import Foundation

/// What `StoreUploader` did, per locale, for the caller to show.
public struct StoreUploadResult: Sendable, Equatable {
    public var versionString: String
    public var lines: [String]
    public var screenshotsUploaded: Int
    public var failures: [String]
    public var ok: Bool { failures.isEmpty }
    public var text: String {
        (["Version \(versionString)"] + lines + (failures.isEmpty ? [] : ["Problems:"] + failures.map { "- " + $0 })).joined(separator: "\n")
    }
}

/// Uploads listing text and screenshot sets to the editable App Store version.
///
/// Per locale: create or update the version localization (description, keywords, promotional text,
/// what's new) and the app info localization (name, subtitle); then, per display type, find or
/// create the screenshot set, upload each file (reserve, PUT parts, commit with MD5), set the order and
/// then delete what was there before. Finally it waits, with backoff, for App Store Connect to finish
/// processing the new screenshots.
public struct StoreUploader: Sendable {
    public struct Options: Sendable {
        public var appID: String
        public var metadata: Bool = true
        public var screenshots: Bool = true
        /// Only these locales; nil means every locale with text or screenshots.
        public var locales: [String]?
        /// Seconds between checks while screenshots process; the last value repeats. Empty skips the wait.
        public var processingBackoff: [Double] = [2, 4, 8, 15, 30]
        public init(appID: String, metadata: Bool = true, screenshots: Bool = true, locales: [String]? = nil) {
            self.appID = appID; self.metadata = metadata; self.screenshots = screenshots; self.locales = locales
        }
    }

    let asc: AppStoreConnect
    let readFile: @Sendable (String) throws -> Data
    let sleep: @Sendable (Double) async -> Void

    public init(asc: AppStoreConnect, readFile: @escaping @Sendable (String) throws -> Data = { try Data(contentsOf: URL(fileURLWithPath: $0)) },
                sleep: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) {
        self.asc = asc; self.readFile = readFile; self.sleep = sleep
    }

    public func upload(sets: [StoreScreenshotSet], listing: [String: LocaleListing], options o: Options,
                       progress: @Sendable (String) -> Void = { _ in }) async throws -> StoreUploadResult {
        guard let version = try await asc.editableVersion(appID: o.appID) else {
            throw AppDevError.invalid("App \(o.appID) has no editable App Store version. Create the next version in App Store Connect first.")
        }
        var lines: [String] = [], failures: [String] = []
        var uploaded = 0
        var vlocs = try await asc.versionLocalizations(versionID: version.id)
        let infos = try await asc.typedAppInfos(appID: o.appID)
        let info = infos.first(where: \.isEditable) ?? infos.first
        let infoLocs = try await info.asyncMapUploader { try await asc.infoLocalizations(appInfoID: $0.id) } ?? []

        var locales = Set(o.metadata ? Array(listing.keys) : [])
        if o.screenshots { locales.formUnion(sets.map(\.locale)) }
        if let only = o.locales { locales.formIntersection(only) }
        var pendingSets: [(locale: String, setID: String, ids: [String])] = []

        for locale in locales.sorted() {
            try Task.checkCancellation()
            var parts: [String] = []
            let text = listing[locale]
            // Version localization (needed for screenshots too).
            var vloc = vlocs.first { $0.locale == locale }
            if o.metadata, let t = text {
                let u = VersionLocalizationUpdate(description: t.description.nilIfEmpty, keywords: t.keywords.nilIfEmpty,
                                                  promotionalText: t.promotionalText.nilIfEmpty, whatsNew: t.whatsNew.nilIfEmpty)
                do {
                    if let v = vloc {
                        if !u.attributes.isEmpty { try await asc.updateVersionLocalization(id: v.id, u) }
                    } else {
                        let created = try await asc.createVersionLocalization(versionID: version.id, locale: locale, u)
                        vloc = created; vlocs.append(created)
                    }
                    if !u.attributes.isEmpty { parts.append("text (\(u.attributes.keys.sorted().joined(separator: ", ")))") }
                } catch { failures.append("\(locale) text: \(error)") }
                let iu = InfoLocalizationUpdate(name: t.name.nilIfEmpty, subtitle: t.subtitle.nilIfEmpty)
                if !iu.attributes.isEmpty {
                    do {
                        if let i = infoLocs.first(where: { $0.locale == locale }) { try await asc.updateInfoLocalization(id: i.id, iu) }
                        else if let info { try await asc.createInfoLocalization(appInfoID: info.id, locale: locale, iu) }
                        else { throw AppDevError.invalid("the app has no appInfo record") }
                        parts.append("name and subtitle")
                    } catch { failures.append("\(locale) name/subtitle: \(error)") }
                }
            }
            if o.screenshots {
                let localeSets = sets.filter { $0.locale == locale }
                if !localeSets.isEmpty && vloc == nil {
                    do {
                        let created = try await asc.createVersionLocalization(versionID: version.id, locale: locale, VersionLocalizationUpdate())
                        vloc = created; vlocs.append(created)
                    } catch { failures.append("\(locale): could not create the localization for screenshots: \(error)") }
                }
                if let vloc, !localeSets.isEmpty {
                    var existing: [ASCScreenshotSet]?
                    do { existing = try await asc.screenshotSets(localizationID: vloc.id) }
                    catch is CancellationError { throw CancellationError() }
                    catch { failures.append("\(locale): could not read the existing screenshot sets, so its screenshots were not touched: \(error)") }
                    if let existing {
                        for s in localeSets {
                            try Task.checkCancellation()
                            progress("\(locale) \(s.displayType): uploading \(s.files.count)")
                            do {
                                let set: ASCScreenshotSet
                                if let e = existing.first(where: { $0.displayType == s.displayType }) { set = e }
                                else { set = try await asc.createScreenshotSet(localizationID: vloc.id, displayType: s.displayType) }
                                let ids = try await replaceScreenshots(set: set, files: s.files)
                                uploaded += ids.count
                                pendingSets.append((locale, set.id, ids))
                                parts.append("\(ids.count) \(s.displayType)")
                            } catch is CancellationError { throw CancellationError() }
                            catch { failures.append("\(locale) \(s.displayType): \(error)") }
                        }
                    }
                }
            }
            lines.append("\(locale): " + (parts.isEmpty ? "nothing to change" : parts.joined(separator: ", ")))
        }

        // Screenshot processing: App Store Connect checks each image after the commit.
        if !pendingSets.isEmpty && !o.processingBackoff.isEmpty {
            var waiting = pendingSets
            var attempt = 0
            while !waiting.isEmpty {
                var still: [(locale: String, setID: String, ids: [String])] = []
                for p in waiting {
                    let shots = (try? await asc.screenshots(setID: p.setID)) ?? []
                    let mine = shots.filter { p.ids.contains($0.id) }
                    for s in mine where s.state == "FAILED" { failures.append("\(p.locale) \(s.fileName): App Store Connect rejected the image after upload.") }
                    if mine.contains(where: { $0.state != "COMPLETE" && $0.state != "FAILED" }) { still.append(p) }
                }
                waiting = still
                guard !waiting.isEmpty else { break }
                guard attempt < o.processingBackoff.count * 2 else {
                    lines.append("Some screenshots are still processing in App Store Connect; check them there in a few minutes.")
                    break
                }
                await sleep(o.processingBackoff[min(attempt, o.processingBackoff.count - 1)])
                attempt += 1
            }
        }
        return StoreUploadResult(versionString: "\(version.versionString) [\(version.state)]", lines: lines,
                                 screenshotsUploaded: uploaded, failures: failures)
    }

    /// App Store Connect keeps at most this many screenshots in one set.
    static let setCapacity = 10
    static let uploadConcurrency = 3

    /// Uploads the new files first, puts them in order, and only then deletes what was there before, so a
    /// failure partway leaves the old set in place. When old plus new would pass the set's capacity of 10,
    /// the oldest surplus screenshots are deleted up front, because Apple would refuse the reservation.
    /// Returns the new screenshot ids in file order.
    func replaceScreenshots(set: ASCScreenshotSet, files: [String]) async throws -> [String] {
        // Read every file before anything changes on the server.
        let datas = try files.map { try readFile($0) }
        var old = try await asc.screenshots(setID: set.id).map(\.id)
        let overflow = old.count + files.count - Self.setCapacity
        if overflow > 0 {
            let drop = Array(old.suffix(overflow))
            for id in drop { try await asc.deleteScreenshot(id: id) }
            old.removeLast(overflow)
        }
        let created = LockedList<String>()
        let asc = self.asc
        let ids: [String]
        do {
            ids = try await boundedMap(Array(zip(files, datas)), limit: Self.uploadConcurrency) { _, pair in
                let r = try await asc.uploadScreenshot(setID: set.id, fileName: (pair.0 as NSString).lastPathComponent, data: pair.1)
                created.append(r.id)
                return r.id
            }
        } catch {
            // Don't leave half a batch next to the old set.
            for id in created.all { try? await asc.deleteScreenshot(id: id) }
            throw error
        }
        if ids.count > 1 || !old.isEmpty { try await asc.reorderScreenshots(setID: set.id, ids: ids + old.filter { !ids.contains($0) }) }
        for id in old { try await asc.deleteScreenshot(id: id) }
        return ids
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension Optional {
    func asyncMapUploader<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await f(self)
    }
}
