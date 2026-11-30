import Foundation

/// Paths as a paired computer sends them: POSIX (`/Users/m/src/app`, `~/src`) from a Mac or Linux,
/// native (`C:\Users\sam\Websites\App`, `\\server\share\x`) from Windows. The phone only shows,
/// shortens and compares them; it never opens them, so this is string work, not `URL`.
public enum ComputerPath {
    /// True for a Windows path: a drive letter (`C:`, `C:\`, `C:/`), a UNC path (`\\server`), or
    /// backslashes with no forward slash. `os` (`HostInfo.os`), when known, decides.
    public static func isWindows(_ path: String, os: String? = nil) -> Bool {
        if let os { return os.lowercased() == "windows" }
        if hasDrive(path) || path.hasPrefix("\\\\") { return true }
        return path.contains("\\") && !path.contains("/")
    }

    /// The separator to join with: `\` on Windows, `/` elsewhere.
    public static func separator(for path: String, os: String? = nil) -> String {
        isWindows(path, os: os) ? "\\" : "/"
    }

    /// The parts between separators, without empty ones. A Windows path splits on both `\` and `/`
    /// (Windows accepts either); a POSIX path only on `/`. The drive stays as its own part (`C:`).
    public static func components(_ path: String, os: String? = nil) -> [String] {
        let windows = isWindows(path, os: os)
        return path.split { $0 == "/" || (windows && $0 == "\\") }.map(String.init)
    }

    /// The file or folder name: `App` from `C:\Users\sam\Websites\App\`, `app` from `/src/app/`.
    /// A root gives the root (`C:`, `/`). Empty for an empty path.
    public static func lastComponent(_ path: String, os: String? = nil) -> String {
        if let last = components(path, os: os).last { return last }
        return path.isEmpty ? "" : (isWindows(path, os: os) ? path.replacingOccurrences(of: "\\", with: "") : "/")
    }

    /// The extension of the last part, without the dot and as written (`swift`, `PNG`). Empty when
    /// there is none, and for names that only start with a dot (`.gitignore`).
    public static func pathExtension(_ path: String, os: String? = nil) -> String {
        let name = lastComponent(path, os: os)
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...])
    }

    /// `name` inside `directory`, with the directory's own separator.
    public static func appending(_ name: String, to directory: String, os: String? = nil) -> String {
        let sep = separator(for: directory, os: os)
        var dir = directory
        while dir.count > 1, let last = dir.last, last == "/" || (sep == "\\" && last == "\\") {
            // Keep "C:\" and "/" whole.
            if sep == "\\", dir.count == 3, hasDrive(dir) { break }
            dir.removeLast()
        }
        if dir.hasSuffix(sep) || (sep == "/" && dir == "/") { return dir + name }
        return dir + sep + name
    }

    /// The last `count` parts joined with the path's separator (`Websites\App`, `src/app`).
    public static func tail(_ path: String, count: Int, os: String? = nil) -> String {
        components(path, os: os).suffix(max(count, 0)).joined(separator: separator(for: path, os: os))
    }

    /// Long paths keep their last three parts behind an ellipsis (`...\Websites\App\main.rs`).
    public static func abbreviate(_ path: String, keep: Int = 3, os: String? = nil) -> String {
        let parts = components(path, os: os)
        guard parts.count > keep else { return path }
        let sep = separator(for: path, os: os)
        return "..." + sep + parts.suffix(keep).joined(separator: sep)
    }

    /// Whether two paths name the same folder: separators and trailing separators don't matter, and
    /// Windows paths compare without case.
    public static func same(_ a: String, _ b: String, os: String? = nil) -> Bool {
        let windows = os.map { $0.lowercased() == "windows" } ?? (isWindows(a) || isWindows(b))
        let kind = windows ? "windows" : "mac"
        let ca = components(a, os: kind), cb = components(b, os: kind)
        if windows { return ca.map { $0.lowercased() } == cb.map { $0.lowercased() } }
        return a.hasPrefix("/") == b.hasPrefix("/") && ca == cb
    }

    private static func hasDrive(_ path: String) -> Bool {
        let c = Array(path.prefix(3))
        guard c.count >= 2, c[0].isASCII, c[0].isLetter, c[1] == ":" else { return false }
        return c.count == 2 || c[2] == "\\" || c[2] == "/"
    }
}
