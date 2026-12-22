import Foundation

/// Xcode's compilation cache for the builds JoinerCode runs (`COMPILATION_CACHE_*`, Xcode 26 and later).
///
/// Compiled files are kept by content in one folder per computer, so a second worktree, a clean build or a
/// branch switch reuses them. Prefix mapping turns the project's own path into a fixed one, which is what
/// lets two checkouts share an entry. Debug builds only: an archive or Release build is compiled as the
/// project says. Older Xcodes ignore settings they don't know.
public enum CompilationCache {
    /// Xcode trims the folder to this size.
    public static let sizeLimit = "5G"
    /// Below this much free disk the cache isn't used: it would take the space the build itself needs.
    public static let minFreeBytes: UInt64 = 10 * 1_073_741_824
    /// A file with this name in the project turns the cache off for it.
    public static let optOutFile = ".joiner/no-compilation-cache"
    /// Suffix on the `run` role's mode that asks a build Mac to use its cache.
    static let modeSuffix = "-cc"

    public static var localFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/JoinerCode/CompilationCache")
    }

    /// Only the default is turned on, so a project that sets `COMPILATION_CACHE_ENABLE_CACHING` keeps its choice.
    static func settings(folder: String) -> [(key: String, value: String)] {
        [("COMPILATION_CACHE_ENABLE_CACHING_DEFAULT", "YES"),
         ("COMPILATION_CACHE_CAS_PATH", folder),
         ("COMPILATION_CACHE_LIMIT_SIZE", sizeLimit),
         ("CLANG_ENABLE_PREFIX_MAPPING", "YES"), ("SWIFT_ENABLE_PREFIX_MAPPING", "YES"),
         ("CLANG_ENABLE_PROJECT_PREFIX_MAPPING", "YES"), ("SWIFT_ENABLE_PROJECT_PREFIX_MAPPING", "YES")]
    }

    /// Whether a project opted out, looking in each folder given (the session's project, the .xcodeproj's folder).
    public static func optedOut(_ folders: [String]) -> Bool {
        folders.contains { FileManager.default.fileExists(atPath: $0 + "/" + optOutFile) }
    }

    /// True when a command or its environment already decides about the cache.
    public static func isSetBy(_ text: String) -> Bool {
        text.contains("COMPILATION_CACHE_") || text.contains("XCODE_XCCONFIG_FILE")
    }

    /// Build settings to add to an `xcodebuild` on this Mac, or none: not Debug, already set, opted out, or
    /// too little disk.
    public static func localArguments(configuration: String?, existing: [String], projectFolders: [String],
                                      folder: URL = localFolder, freeBytes: UInt64? = nil,
                                      environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard (configuration ?? "Debug").caseInsensitiveCompare("Debug") == .orderedSame,
              !existing.contains(where: isSetBy), environment["XCODE_XCCONFIG_FILE"] == nil,
              !optedOut(projectFolders), (freeBytes ?? free(at: folder)) >= minFreeBytes else { return [] }
        return settings(folder: folder.path).map { $0.key + "=" + $0.value }
    }

    /// The `run` mode to send to a host: with the cache for a Mac, unless the command or project says no.
    static func remoteMode(_ mode: String, os: HostOS, command: String, projectRoot: URL) -> String {
        guard os == .mac, !isSetBy(command), !optedOut([projectRoot.path]) else { return mode }
        return mode + modeSuffix
    }

    private static func free(at folder: URL) -> UInt64 {
        var probe = folder
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        return UInt64(max(0, v ?? 0))
    }

    /// Part of the Mac `run` script: with a `-cc` mode, writes `<root>/.joiner-cache/xcode.xcconfig` and points
    /// `XCODE_XCCONFIG_FILE` at it, so an `xcodebuild` inside the project's own scripts is covered too. The
    /// file's settings beat the command line, so it turns on only the default, and only for Debug.
    static let runScriptPart = #"""
    if [[ $mode == *-cc ]]; then
      mode=${mode%-cc}
      freekb=$(/bin/df -Pk "$root" 2>/dev/null | /usr/bin/awk 'NR==2 {print $4}')
      if [[ -z $XCODE_XCCONFIG_FILE ]] && (( ${freekb:-0} > \#(minFreeBytes / 1024) )); then
        cache=${root:A}/.joiner-cache
        if /bin/mkdir -p -- "$cache" && print -r -- "\#(settings(folder: "$cache/CompilationCache").map { ($0.key.hasSuffix("_DEFAULT") ? $0.key + "[config=Debug]" : $0.key) + " = " + $0.value }.joined(separator: "\n"))" > "$cache/xcode.xcconfig.$$" \
           && /bin/mv -f -- "$cache/xcode.xcconfig.$$" "$cache/xcode.xcconfig"; then
          export XCODE_XCCONFIG_FILE=$cache/xcode.xcconfig
        fi
      fi
    fi

    """#
}
