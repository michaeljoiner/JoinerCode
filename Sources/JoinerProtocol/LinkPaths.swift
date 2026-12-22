#if os(macOS)
import Foundation

/// Path rules the terminal and the daemon share when they follow a link.
public enum LinkPaths {
    /// `a.swift:12:5` → ("a.swift", 12, 5); `a.swift#L12` → ("a.swift", 12, nil).
    public static func splitPosition(_ s: String) -> (String, Int?, Int?) {
        if let r = s.range(of: #"#L(\d+)(?:C\d+)?(?:-L?\d+(?:C\d+)?)?$"#, options: .regularExpression) {
            let n = Int(s[r].dropFirst(2).prefix { $0.isNumber })
            return (String(s[..<r.lowerBound]), n, nil)
        }
        if let r = s.range(of: #":(\d+)(?::(\d+))?(?:[-–]\d+(?::\d+)?)?:?$"#, options: .regularExpression) {
            let start = s[r].split { $0 == "-" || $0 == "–" }.first ?? s[r]
            let nums = start.split(separator: ":").compactMap { Int($0) }
            return (String(s[..<r.lowerBound]), nums.first, nums.count > 1 ? nums[1] : nil)
        }
        return (s, nil, nil)
    }

    /// Folders never searched for a bare file name.
    public static let skippedFolders: Set<String> = [".git", "node_modules", ".build", "build", "DerivedData", "Pods",
                                                     ".gradle", "dist", ".next", "vendor", "venv", ".venv"]

    /// The single file called `name` within a few levels of `base`; nil when there are none or several.
    public static func findUnique(named name: String, under base: String, maxDepth: Int = 6, maxEntries: Int = 50_000) -> String? {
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
}
#endif
