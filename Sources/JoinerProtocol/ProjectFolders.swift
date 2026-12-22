import Foundation

/// Folders on the Mac a client may turn into projects (`Command.listFolders`). Only folders inside the
/// Mac user's home are listed, never hidden ones.
public struct FolderListing: Codable, Sendable, Hashable {
    /// The folder listed; nil for the starting page (`shortcuts` only).
    public var path: String?
    /// One level up, while that is still inside home.
    public var parent: String?
    public var folders: [FolderEntry]
    /// Where projects usually live: home, ~/Developer, ~/Websites and the like, and the folders that
    /// already hold projects.
    public var shortcuts: [FolderEntry]

    public init(path: String?, parent: String?, folders: [FolderEntry], shortcuts: [FolderEntry]) {
        self.path = path; self.parent = parent; self.folders = folders; self.shortcuts = shortcuts
    }
}

public struct FolderEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: String { path }
    public var name: String
    public var path: String
    /// Set when the folder is already a project.
    public var projectID: ProjectID?
    /// What the folder looks like it holds (an Xcode project, a Gradle build...), when it says.
    public var kind: ProjectKind?

    public init(name: String, path: String, projectID: ProjectID? = nil, kind: ProjectKind? = nil) {
        self.name = name; self.path = path; self.projectID = projectID; self.kind = kind
    }
}

/// What a project folder holds. When its top level says nothing, the app is often one folder down
/// (`bible/Ember`, or `Relay/ios` beside `Relay/android`), so the subfolders get a look too.
public enum ProjectKindDetector {
    public static func detect(_ url: URL) -> ProjectKind {
        let own = kindOfFolder(url)
        if own != .other { return own }
        let skip: Set<String> = ["node_modules", "build", "Build", "DerivedData", "Pods", "dist", "out", "vendor", "third_party"]
        let subfolders = ((try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && !skip.contains($0.lastPathComponent) }
        var apple = false, android = false, web = false, mac = false
        for d in subfolders {
            switch kindOfFolder(d) {
            case .ios: apple = true
            case .android: android = true
            case .iosAndAndroid: apple = true; android = true
            case .mixed: apple = true; web = true
            case .web: web = true
            case .mac: mac = true
            case .other: break
            }
        }
        if apple && android { return .iosAndAndroid }
        if android { return .android }
        if apple { return web ? .mixed : .ios }
        if mac { return .mac }
        if web { return .web }
        return .other
    }

    /// The folder's own top level only.
    public static func kindOfFolder(_ url: URL) -> ProjectKind {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
        func read(_ file: String) -> String { (try? String(contentsOfFile: url.appendingPathComponent(file).path, encoding: .utf8)) ?? "" }
        let packageIsIOS = names.contains("Package.swift") && read("Package.swift").contains(".iOS")
        let hasApple = names.contains { $0.hasSuffix(".xcodeproj") || $0.hasSuffix(".xcworkspace") }
            || names.contains("project.yml") || packageIsIOS
        let hasAndroid = names.contains { $0.hasPrefix("build.gradle") || $0.hasPrefix("settings.gradle") }
        let hasWeb = names.contains("package.json") || names.contains { $0.hasPrefix("next.config") }
        if hasApple && hasAndroid { return .iosAndAndroid }
        if hasAndroid { return .android }
        if hasApple { return .ios }
        if names.contains("Package.swift") { return .mac }
        if hasWeb { return .web }
        return .other
    }

    /// A new project's tile color, stable for its name.
    public static func color(for name: String) -> String {
        let palette = ["#2f6bff", "#e0613a", "#1fa37a", "#8a5cf6", "#d6457a", "#c79a1f"]
        return palette[name.unicodeScalars.reduce(0) { ($0 &+ Int($1.value)) % 9973 } % palette.count]
    }
}

/// Reply payload of `Command.readFile`: a file to show on the phone. Text kinds come as `text`;
/// images and PDFs as base64 `data`. An HTML page's local pictures are inlined so it renders alone.
public struct FilePreview: Codable, Sendable, Hashable {
    /// `file`: any other file (a Word or Excel document, a video, an archive), sent as `data` for the
    /// device to open with its own viewer or share. Clients older than it can't decode it.
    public enum Kind: String, Codable, Sendable { case html, markdown, text, image, pdf, file }
    public var path: String
    public var kind: Kind
    public var mediaType: String
    public var text: String?
    public var data: String?
    /// The file was longer than what came back.
    public var truncated: Bool?
    /// The Markdown a saved page was made from, when `text` is the page made of it.
    public var source: String?

    public init(path: String, kind: Kind, mediaType: String, text: String? = nil, data: String? = nil, truncated: Bool? = nil, source: String? = nil) {
        self.source = source
        self.path = path; self.kind = kind; self.mediaType = mediaType; self.text = text; self.data = data; self.truncated = truncated
    }

    /// Extensions shown as plain text.
    public static let textExtensions: Set<String> = [
        "txt", "log", "json", "jsonl", "csv", "tsv", "yaml", "yml", "toml", "ini", "cfg", "conf", "env.example", "xml", "plist",
        "swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "sh", "zsh", "bash", "fish", "ps1", "bat", "kt", "kts", "java",
        "gradle", "rs", "go", "rb", "php", "c", "h", "m", "mm", "cpp", "hpp", "cc", "cs", "css", "scss", "sass", "less",
        "sql", "graphql", "proto", "lua", "dart", "r", "scala", "vue", "svelte", "diff", "patch", "rst", "tex", "srt", "vtt",
    ]

    /// The file types a preview shows, by extension (lowercased, no dot). Nil: no preview by name
    /// (`documentMediaType` says whether it still goes as a `file`).
    public static func kind(forExtension ext: String) -> (Kind, String)? {
        let ext = ext.lowercased()
        switch ext {
        case "html", "htm": return (.html, "text/html")
        case "md", "markdown", "mdx": return (.markdown, "text/markdown")
        case "svg": return (.html, "image/svg+xml")
        case "png": return (.image, "image/png")
        case "jpg", "jpeg": return (.image, "image/jpeg")
        case "gif": return (.image, "image/gif")
        case "webp": return (.image, "image/webp")
        case "heic": return (.image, "image/heic")
        case "bmp": return (.image, "image/bmp")
        case "tif", "tiff": return (.image, "image/tiff")
        case "pdf": return (.pdf, "application/pdf")
        default:
            if textExtensions.contains(ext) { return (.text, "text/plain") }
            if let media = documentMediaType(ext) { return (.file, media) }
            return nil
        }
    }

    /// Documents, media and archives a device opens with its own viewer (`Kind.file`).
    public static func documentMediaType(_ ext: String) -> String? {
        switch ext.lowercased() {
        case "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "doc": "application/msword"
        case "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "xls": "application/vnd.ms-excel"
        case "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "ppt": "application/vnd.ms-powerpoint"
        case "key": "application/vnd.apple.keynote"
        case "pages": "application/vnd.apple.pages"
        case "numbers": "application/vnd.apple.numbers"
        case "rtf": "application/rtf"
        case "odt": "application/vnd.oasis.opendocument.text"
        case "ods": "application/vnd.oasis.opendocument.spreadsheet"
        case "epub": "application/epub+zip"
        case "zip": "application/zip"
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        case "webm": "video/webm"
        case "mp3": "audio/mpeg"
        case "m4a": "audio/mp4"
        case "wav": "audio/wav"
        case "aac": "audio/aac"
        case "ics": "text/calendar"
        case "vcf": "text/vcard"
        case "usdz": "model/vnd.usdz+zip"
        default: nil
        }
    }
}

/// One file an agent made or changed, for the Files list on another device (`Command.listAgentFiles`).
/// Open it with `Command.readFile`.
public struct AgentFile: Codable, Sendable, Hashable, Identifiable {
    public var id: String { path }
    /// Absolute path on the computer.
    public var path: String
    public var size: Int
    public var modified: Date
    /// How a preview shows it; nil when the computer can only describe it (a client may still ask).
    public var kind: FilePreview.Kind?
    /// The agent wrote it with a tool (else it was found in the agent's folders, changed while it ran).
    public var written: Bool?

    public init(path: String, size: Int, modified: Date, kind: FilePreview.Kind?, written: Bool? = nil) {
        self.path = path; self.size = size; self.modified = modified; self.kind = kind; self.written = written
    }
}
