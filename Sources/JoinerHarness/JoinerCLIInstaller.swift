import Foundation
import Darwin
import Synchronization
import JoinerProcess

/// Keeps a copy of the `joiner` CLI in a folder the daemon owns (`<supportRoot>/bin/joiner`), so the
/// hooks, status line and MCP command written into session settings survive a deleted or rebuilt app
/// bundle. Deleting `build/` once left every hook pointing at a missing file: Claude Code treats exit 127
/// as non-blocking, so the build slot, edit claims and the coordinator guard were off until a restart.
///
/// The daemon calls `refresh()` at start and before each launch. It copies the bundle's `joiner` only
/// when the installed copy is missing or differs, through a temporary file in the same folder that must
/// run (`joiner skills list`) before it is renamed over the old one, so a hook never sees half a file.
public final class JoinerCLIInstaller: Sendable {
    /// The bundle's `joiner` (next to joinerd). Nil when there is none.
    public let source: String?
    public let destination: URL
    /// Command the new copy must run with exit 0 before it replaces the old one.
    private let verifyArguments: [String]
    /// Identity of the source file the installed copy was last checked against.
    private let checked = Mutex<FileStamp?>(nil)

    struct FileStamp: Equatable, Sendable {
        var device: Int32, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int
    }

    public init(source: String?, binDir: URL, verifyArguments: [String] = ["skills", "list"]) {
        self.source = source
        self.destination = binDir.appending(path: "joiner")
        self.verifyArguments = verifyArguments
    }

    public static func defaultBinDir(supportRoot: URL) -> URL { supportRoot.appending(path: "bin") }

    /// Installs or updates the copy when needed and returns the path hooks should call: the installed
    /// copy when it exists, else the source. Nil when neither exists. Cheap when nothing changed (two stats).
    @discardableResult
    public func refresh(log: ((String) -> Void)? = nil) -> String? {
        let dest = destination.path
        guard let source, let stamp = Self.stamp(source) else {
            return FileManager.default.isExecutableFile(atPath: dest) ? dest : nil
        }
        let installed = FileManager.default.isExecutableFile(atPath: dest)
        if installed, checked.withLock({ $0 == stamp }) { return dest }
        if installed, FileManager.default.contentsEqual(atPath: source, andPath: dest) {
            checked.withLock { $0 = stamp }
            return dest
        }
        do {
            try install(from: source)
            checked.withLock { $0 = stamp }
            log?("joiner CLI installed at \(dest)")
            return dest
        } catch {
            log?("joiner CLI install failed: \(error)")
            if installed { return dest }   // an older working copy beats one that may vanish with the bundle
            return source
        }
    }

    /// Copy to a temporary name in the same folder, check it runs, then rename over the old copy.
    func install(from source: String) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appending(path: ".joiner-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: URL(fileURLWithPath: source), to: tmp)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.path)
        let r = ChildProcess.runBlocking(ChildProcessSpec(executable: tmp.path, arguments: verifyArguments,
                                                          timeout: .seconds(10), outputLimit: 64 * 1024))
        guard r.succeeded else {
            throw HarnessError.io("The copied joiner did not run (exit \(r.exitCode)\(r.timedOut ? ", timed out" : ""))")
        }
        guard Darwin.rename(tmp.path, destination.path) == 0 else {
            throw HarnessError.io("Cannot move joiner into place: \(String(cString: strerror(errno)))")
        }
    }

    static func stamp(_ path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileStamp(device: st.st_dev, inode: st.st_ino, size: st.st_size,
                         seconds: st.st_mtimespec.tv_sec, nanoseconds: st.st_mtimespec.tv_nsec)
    }
}
