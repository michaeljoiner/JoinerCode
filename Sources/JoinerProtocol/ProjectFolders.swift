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
    public enum Kind: String, Codable, Sendable { case html, markdown, text, image, pdf }
    public var path: String
    public var kind: Kind
    public var mediaType: String
    public var text: String?
    public var data: String?
    /// The file was longer than what came back.
    public var truncated: Bool?

    public init(path: String, kind: Kind, mediaType: String, text: String? = nil, data: String? = nil, truncated: Bool? = nil) {
        self.path = path; self.kind = kind; self.mediaType = mediaType; self.text = text; self.data = data; self.truncated = truncated
    }

    /// The file types a preview shows, by extension (lowercased, no dot).
    public static func kind(forExtension ext: String) -> (Kind, String)? {
        switch ext.lowercased() {
        case "html", "htm": (.html, "text/html")
        case "md", "markdown": (.markdown, "text/markdown")
        case "txt", "log", "json", "csv", "tsv", "yaml", "yml", "swift", "py", "js", "ts", "sh", "xml": (.text, "text/plain")
        case "svg": (.html, "image/svg+xml")
        case "png": (.image, "image/png")
        case "jpg", "jpeg": (.image, "image/jpeg")
        case "gif": (.image, "image/gif")
        case "webp": (.image, "image/webp")
        case "heic": (.image, "image/heic")
        case "pdf": (.pdf, "application/pdf")
        default: nil
        }
    }
}
