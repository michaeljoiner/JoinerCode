import Foundation
import os
import JoinerProtocol

/// Pages kept on this iPhone: the last list, and every page opened here, so they still open while the
/// computer is asleep or out of reach. One folder per computer, out of device backups, gone when the
/// computer is forgotten. Reads and writes files: call it off the main actor.
struct PageCache: Sendable {
    private let folder: URL

    init(computerID: String) {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        folder = base.appending(path: "pages-\(computerID)", directoryHint: .isDirectory)
    }

    private var listURL: URL { folder.appending(path: "list.json") }

    /// A page saved again has a new time and size, so its old copy is never shown as the new one.
    private static func fileName(_ p: SavedPage) -> String {
        let id = p.id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "\(id)-\(Int(p.updatedAt.timeIntervalSince1970))-\(p.size).json"
    }

    func list() -> [SavedPage] {
        guard let data = try? Data(contentsOf: listURL) else { return [] }
        return (try? JoinerWire.decoder.decode([SavedPage].self, from: data)) ?? []
    }

    /// Saves the list and drops copies of pages that were deleted or saved again since.
    func save(_ pages: [SavedPage]) {
        guard let data = try? JoinerWire.encoder.encode(pages) else { return }
        write(data, to: listURL)
        let keep = Set(pages.map(Self.fileName) + [listURL.lastPathComponent])
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !keep.contains(name) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    /// The `FilePreview` JSON of a page opened before.
    func content(_ page: SavedPage) -> String? {
        (try? Data(contentsOf: folder.appending(path: Self.fileName(page)))).map { String(decoding: $0, as: UTF8.self) }
    }

    func save(_ json: String, for page: SavedPage) { write(Data(json.utf8), to: folder.appending(path: Self.fileName(page))) }

    func clear() { try? FileManager.default.removeItem(at: folder) }

    private func write(_ data: Data, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var dir = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            AppLog.cache.error("Keeping a page failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
