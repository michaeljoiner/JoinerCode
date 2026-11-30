import Foundation
import JoinerProtocol

// Adding a project from a client that can't open a folder picker on the Mac (the phone): it browses
// the Mac's folders with `listFolders` and picks one, or names a new one, with `addProject`. Both
// stay inside the Mac user's home and skip hidden folders.

extension Daemon {
    /// Where projects usually live, checked in this order.
    static let projectShortcutNames = ["Websites", "Developer", "Projects", "Code", "code", "src", "GitHub", "Documents", "Desktop"]

    var homeFolder: URL { URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath() }

    /// `path` resolved, when it is home or inside it.
    func insideHome(_ path: String) -> URL? {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        let home = homeFolder.path
        guard url.path == home || url.path.hasPrefix(home + "/") else { return nil }
        return url
    }

    func handleListFolders(_ c: Connection, _ rid: String, path: String?) {
        let projectsByPath = Dictionary(projects.values.map { (URL(fileURLWithPath: $0.rootPath).standardizedFileURL.path, $0.id) },
                                        uniquingKeysWith: { a, _ in a })
        let fm = FileManager.default
        let home = homeFolder
        @Sendable func entry(_ url: URL) -> FolderEntry {
            FolderEntry(name: url.path == home.path ? "Home" : url.lastPathComponent, path: url.path,
                        projectID: projectsByPath[url.path])
        }
        // Starting places: home, the usual code folders that exist, and the folders projects live in.
        var shortcuts: [FolderEntry] = [entry(homeFolder)]
        var seen: Set<String> = [homeFolder.path]
        for name in Self.projectShortcutNames {
            let u = homeFolder.appendingPathComponent(name)
            var dir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &dir), dir.boolValue, seen.insert(u.path).inserted { shortcuts.append(entry(u)) }
        }
        for p in projects.values where p.id != "joinercode-scratch" {
            let parent = URL(fileURLWithPath: p.rootPath).deletingLastPathComponent().standardizedFileURL
            if insideHome(parent.path) != nil, seen.insert(parent.path).inserted { shortcuts.append(entry(parent)) }
        }

        guard let path else {
            reply(c, rid, true, payload: Self.json(FolderListing(path: nil, parent: nil, folders: [], shortcuts: shortcuts)))
            return
        }
        guard let url = insideHome(path) else { reply(c, rid, false, "Only folders in your home folder can be listed."); return }
        // Up to 400 directory reads: off the daemon queue, back on it only to reply.
        Self.folderQueue.async { [self, shortcuts] in
            let listing = Self.listFolder(url, home: home, shortcuts: shortcuts, entry: entry)
            queue.async { self.reply(c, rid, true, payload: Self.json(listing)) }
        }
    }

    private static let folderQueue = DispatchQueue(label: "joinerd.folders", qos: .utility)

    private static func listFolder(_ url: URL, home: URL, shortcuts: [FolderEntry],
                                   entry: (URL) -> FolderEntry) -> FolderListing {
        let fm = FileManager.default
        let children = ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
                                                     options: [.skipsHiddenFiles])) ?? [])
            .filter { u in
                let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                return v?.isDirectory == true && v?.isPackage != true && u.lastPathComponent != "Library"
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .prefix(400)
            .map { u -> FolderEntry in
                var e = entry(u)
                // What each folder holds, from its top level only (cheap: one directory read each).
                let kind = ProjectKindDetector.kindOfFolder(u)
                e.kind = kind == .other ? nil : kind
                return e
            }
        let parent = url.path == home.path ? nil : url.deletingLastPathComponent().path
        return FolderListing(path: url.path, parent: parent, folders: Array(children), shortcuts: shortcuts)
    }

    func handleAddProject(_ c: Connection, _ rid: String, path: String, create: Bool) {
        guard let url = insideHome(path), url.path != homeFolder.path else {
            reply(c, rid, false, "Pick a folder inside your home folder."); return
        }
        let name = url.lastPathComponent
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { reply(c, rid, false, "That name can't be a folder."); return }
        let fm = FileManager.default
        var dir: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &dir)
        if exists, !dir.boolValue { reply(c, rid, false, "\(name) is a file, not a folder."); return }
        if !exists {
            guard create else { reply(c, rid, false, "There is no folder at \(url.path)."); return }
            guard fm.fileExists(atPath: url.deletingLastPathComponent().path) else {
                reply(c, rid, false, "The folder it would go in doesn't exist."); return
            }
            do { try fm.createDirectory(at: url, withIntermediateDirectories: false) } catch {
                reply(c, rid, false, "Couldn't create the folder: \(error.localizedDescription)"); return
            }
            log("created project folder \(url.path)")
        }
        if let existing = projects.values.first(where: { URL(fileURLWithPath: $0.rootPath).standardizedFileURL.path == url.path }) {
            reply(c, rid, true, payload: Self.json(existing)); return
        }
        let project = Project(name: name, kind: ProjectKindDetector.detect(url), rootPath: url.path,
                              colorHex: ProjectKindDetector.color(for: name))
        projects[project.id] = project
        broadcast(.projectUpserted(project)); markDirty()
        log("project \(name) added at \(url.path)")
        reply(c, rid, true, payload: Self.json(project))
    }

    static func json<T: Encodable>(_ value: T) -> String? {
        (try? JoinerWire.encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }
}
