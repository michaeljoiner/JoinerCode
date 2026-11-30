import AppKit

/// Opens what a ⌘-click in a terminal hands over: a web link, or a file path the agent printed,
/// often relative to its own folder and often with `:line` or `:line:col` on the end.
public enum LinkOpener {
    public struct Target: Equatable, Sendable {
        public var url: URL
        public var line: Int?
        public var column: Int?
    }

    /// Schemes opened as they are. Anything else with a colon is treated as a path (`foo.swift:12`
    /// parses as a URL with scheme "foo.swift"), so another scheme (`ssh:`, `shortcuts:`) resolves to
    /// nothing and the caller decides what to do with it.
    static let schemes: Set<String> = ["http", "https", "mailto"]

    /// File types that run something when opened. Agents write files, so a ⌘-click on one of these
    /// shows it in Finder instead of launching it.
    static let launchingExtensions: Set<String> = ["app", "command", "tool", "terminal", "workflow", "action",
                                                   "scpt", "scptd", "applescript", "jar", "dmg", "pkg", "mpkg",
                                                   "prefpane", "webloc", "inetloc", "fileloc", "shortcut"]

    /// True when opening `url` should reveal it in Finder instead: an executable file or a type that
    /// launches something.
    public static func shouldReveal(_ url: URL, isDirectory: Bool, isExecutable: Bool) -> Bool {
        guard url.isFileURL else { return false }
        if launchingExtensions.contains(url.pathExtension.lowercased()) { return true }
        return !isDirectory && isExecutable
    }

    /// Resolves `raw` against `base`. Nil for a path that doesn't exist.
    public static func resolve(_ raw: String, base: String?,
                               exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Target? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`'\"<>"))
        guard !s.isEmpty else { return nil }
        if let u = URL(string: s), let scheme = u.scheme?.lowercased() {
            if scheme == "file" {
                guard u.isFileURL else { return nil }
                s = u.path(percentEncoded: false)
                if let frag = u.fragment { s += "#" + frag }
            } else if schemes.contains(scheme) {
                return Target(url: u)
            }
        }

        var candidates: [(path: String, line: Int?, column: Int?)] = []
        let (stripped, line, column) = splitPosition(s)
        candidates.append((stripped, line, column))
        if stripped != s { candidates.append((s, nil, nil)) }   // a file name that really has a colon in it

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for c in candidates {
            var p = c.path
            if p == "~" { p = home } else if p.hasPrefix("~/") { p = home + p.dropFirst(1) }
            if p.hasPrefix("$HOME/") { p = home + p.dropFirst(5) }
            if !p.hasPrefix("/") {
                guard let base, !base.isEmpty else { continue }
                p = (base as NSString).appendingPathComponent(p)
            }
            p = (p as NSString).standardizingPath
            if exists(p) { return Target(url: URL(fileURLWithPath: p), line: c.line, column: c.column) }
        }
        return nil
    }

    /// For a ⌘-clicked word Ghostty didn't call a link: trims sentence punctuation, then, for a bare
    /// file name, looks for the one file with that name under `base`.
    public static func resolveLoose(_ word: String, base: String?,
                                    exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Target? {
        let w = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?)]}>…").union(.whitespaces))
        guard !w.isEmpty, w != "." else { return nil }
        if let t = resolve(w, base: base, exists: exists) { return t }
        let (name, line, column) = splitPosition(w)
        guard !name.contains("/"), name.contains("."), let base,
              let found = findUnique(named: name, under: base) else { return nil }
        return Target(url: URL(fileURLWithPath: found), line: line, column: column)
    }

    /// Folders never searched for a bare file name.
    static let skippedFolders: Set<String> = [".git", "node_modules", ".build", "build", "DerivedData", "Pods",
                                              ".gradle", "dist", ".next", "vendor", "venv", ".venv"]

    /// The single file called `name` within a few levels of `base`; nil when there are none or several.
    static func findUnique(named name: String, under base: String, maxDepth: Int = 6, maxEntries: Int = 50_000) -> String? {
        let root = URL(fileURLWithPath: base)
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var match: String?
        var seen = 0
        for case let url as URL in e {
            seen += 1
            if seen > maxEntries { break }
            if e.level > maxDepth { e.skipDescendants(); continue }
            if skippedFolders.contains(url.lastPathComponent) { e.skipDescendants(); continue }
            guard url.lastPathComponent == name else { continue }
            if match != nil { return nil }
            match = url.path
        }
        return match
    }

    /// `a.swift:12:5` → ("a.swift", 12, 5); `a.swift#L12` → ("a.swift", 12, nil).
    public static func splitPosition(_ s: String) -> (String, Int?, Int?) {
        if let r = s.range(of: #"#L(\d+)(?:-L?\d+)?$"#, options: .regularExpression) {
            let n = Int(s[r].dropFirst(2).prefix { $0.isNumber })
            return (String(s[..<r.lowerBound]), n, nil)
        }
        if let r = s.range(of: #":(\d+)(?::(\d+))?:?$"#, options: .regularExpression) {
            let nums = s[r].split(separator: ":").compactMap { Int($0) }
            return (String(s[..<r.lowerBound]), nums.first, nums.count > 1 ? nums[1] : nil)
        }
        return (s, nil, nil)
    }

    /// Opens `raw`. False when it couldn't be resolved.
    @MainActor @discardableResult
    public static func open(_ raw: String, base: String?) -> Bool {
        guard let t = resolve(raw, base: base) else { return false }
        return perform(t)
    }

    /// What opening does; the probe swaps it out to record instead of launching apps.
    @MainActor public static var perform: @MainActor (Target) -> Bool = launch

    @MainActor
    static func launch(_ t: Target) -> Bool {
        guard t.url.isFileURL else {
            guard let scheme = t.url.scheme?.lowercased(), schemes.contains(scheme) else { return false }
            return NSWorkspace.shared.open(t.url)
        }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: t.url.path, isDirectory: &isDir)
        if shouldReveal(t.url, isDirectory: isDir.boolValue,
                        isExecutable: FileManager.default.isExecutableFile(atPath: t.url.path)) {
            NSWorkspace.shared.activateFileViewerSelecting([t.url])
            return true
        }
        if !isDir.boolValue, let line = t.line, openInEditor(t.url, line: line, column: t.column) { return true }
        return NSWorkspace.shared.open(t.url)
    }

    /// Jumps to the line when the file's default app is an editor that takes one.
    @MainActor
    private static func openInEditor(_ file: URL, line: Int, column: Int?) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: file),
              let id = Bundle(url: app)?.bundleIdentifier else { return false }
        let path = file.path(percentEncoded: true)
        let pos = ":\(line)" + (column.map { ":\($0)" } ?? "")
        let schemes = ["com.microsoft.VSCode": "vscode", "com.microsoft.VSCodeInsiders": "vscode-insiders",
                       "com.todesktop.230313mzl4w4u92": "cursor", "com.exafunction.windsurf": "windsurf",
                       "dev.zed.Zed": "zed"]
        if let scheme = schemes[id], let url = URL(string: "\(scheme)://file\(path)\(pos)") {
            return NSWorkspace.shared.open(url)
        }
        if id == "com.apple.dt.Xcode" {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xed")
            p.arguments = ["--line", String(line), file.path]
            return (try? p.run()) != nil
        }
        return false
    }
}
