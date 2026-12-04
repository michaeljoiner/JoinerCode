import Foundation
import JoinerProtocol

// The Files list a phone (or the Windows app) shows for an agent: what its tools wrote, from the
// PostToolUse hooks, plus documents that changed in its folders while it ran. Nothing watches the
// disk: the folders are walked only when a device asks, on a utility queue, with a cap on entries.

/// Paths an agent's edit tools wrote, newest write kept (queue-confined).
struct AgentFilesHub {
    static let perSessionCap = 400
    var written: [SessionID: [String: Date]] = [:]

    mutating func note(_ path: String, session: SessionID, at: Date) {
        var m = written[session, default: [:]]
        m[path] = at
        if m.count > Self.perSessionCap, let oldest = m.min(by: { $0.value < $1.value })?.key { m[oldest] = nil }
        written[session] = m
    }
}

extension Daemon {
    static let agentFileListCap = 200
    private static let agentFilesQueue = DispatchQueue(label: "joinerd.agentfiles", qos: .utility)

    /// From a hook: an Edit, Write, MultiEdit or NotebookEdit call's file. A payload too big to parse
    /// (a long Write) is cut off after the path, so the path is also read from the raw bytes.
    func noteAgentFileWrite(event: String, payload: Data, object obj: [String: Any], sessionID sid: SessionID) {
        guard event == "PostToolUse" else { return }
        var path: String?
        if let tool = obj["tool_name"] as? String {
            guard Self.editTools.contains(tool) else { return }
            let input = obj["tool_input"] as? [String: Any] ?? [:]
            path = (input["file_path"] as? String) ?? (input["notebook_path"] as? String)
        } else {
            path = Self.writtenPath(rawHook: payload)
        }
        guard let raw = path, raw.hasPrefix("/") else { return }
        agentFiles.note(URL(fileURLWithPath: raw).standardizedFileURL.path, session: sid, at: Date())
    }

    /// `"tool_name":"Write"` ... `"file_path":"/x"` from the first 64 KB of a hook payload that didn't parse.
    static func writtenPath(rawHook payload: Data) -> String? {
        let head = String(decoding: payload.prefix(65_536), as: UTF8.self)
        guard let tool = head.firstMatch(of: /"tool_name"\s*:\s*"(\w+)"/), editTools.contains(String(tool.output.1)),
              let m = head.firstMatch(of: /"(?:file_path|notebook_path)"\s*:\s*"((?:[^"\\]|\\.)*)"/) else { return nil }
        let quoted = "\"" + String(m.output.1) + "\""
        return (try? JSONDecoder().decode(String.self, from: Data(quoted.utf8)))
    }

    /// Exact files a session's preview may also read: the ones its tools wrote, wherever they are.
    func writtenFiles(_ sid: SessionID) -> [String] {
        Array((agentFiles.written[sid] ?? [:]).keys)
    }

    func handleListAgentFiles(_ c: Connection, _ rid: String, _ sid: SessionID) {
        guard let s = sessions[sid] else { reply(c, rid, false, "no such session"); return }
        let written = agentFiles.written[sid] ?? [:]
        let folders = Self.previewRoots([s.worktree?.path ?? s.cwd, projects[s.projectID]?.rootPath]).filter { !Self.previewTempRoots.contains($0) }
        let since = s.startedAt.addingTimeInterval(-120)
        let conversation = status.conversationIDs[sid]
        let isClaude = s.harnessID == "claude"
        Self.agentFilesQueue.async { [self] in
            var scan = folders
            if isClaude, let conversation { scan += Self.claudeTempFolders(conversationID: conversation) }
            let files = Self.agentFiles(written: written, scan: scan, since: since)
            queue.async { self.reply(c, rid, true, payload: Self.json(files)) }
        }
    }

    /// Claude Code's per-session temporary folders (`/tmp/claude-<uid>/<cwd>/<conversation>/`), where
    /// its scratchpad lives.
    static func claudeTempFolders(conversationID: String) -> [String] {
        let base = "/private/tmp/claude-\(getuid())"
        guard !conversationID.isEmpty, !conversationID.contains("/"),
              let dirs = try? FileManager.default.contentsOfDirectory(atPath: base) else { return [] }
        return dirs.map { "\(base)/\($0)/\(conversationID)" }.filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Folders never walked: dependencies, build output, caches.
    static let agentFileSkippedFolders: Set<String> = [
        "node_modules", ".build", "build", "Build", "DerivedData", "Pods", "Carthage", "dist", "target", "vendor",
        "third_party", ".gradle", "__pycache__", ".venv", "venv", "Library", "Applications", "Music", "Movies",
        "Pictures", ".Trash", "out", "obj", "bin",
    ]

    /// Written files that still exist (any kind), then documents under `scan` changed since `since`,
    /// newest first, deduplicated, at most `agentFileListCap`. A folder scan sees documents, pages,
    /// pictures and data only: code the agent changed is in Changes.
    static func agentFiles(written: [String: Date], scan: [String], since: Date, visitCap: Int = 20_000) -> [AgentFile] {
        let fm = FileManager.default
        var out: [String: AgentFile] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
        for path in written.keys {
            let url = URL(fileURLWithPath: path)
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                  previewAllowed(url.resolvingSymlinksInPath(), roots: [url.resolvingSymlinksInPath().path]) else { continue }
            out[path] = AgentFile(path: path, size: v.fileSize ?? 0, modified: v.contentModificationDate ?? since,
                                  kind: FilePreview.kind(forExtension: url.pathExtension)?.0, written: true)
        }
        var visited = 0
        for root in scan {
            guard let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in e {
                visited += 1
                if visited > visitCap { break }
                guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                if v.isDirectory == true {
                    if agentFileSkippedFolders.contains(url.lastPathComponent) || e.level > 6 { e.skipDescendants() }
                    continue
                }
                guard v.isRegularFile == true, let modified = v.contentModificationDate, modified >= since,
                      let kind = FilePreview.kind(forExtension: url.pathExtension)?.0, isDocument(url, kind: kind) else { continue }
                let path = url.standardizedFileURL.path
                guard out[path] == nil, previewAllowed(url.resolvingSymlinksInPath(), roots: [root]) else { continue }
                out[path] = AgentFile(path: path, size: v.fileSize ?? 0, modified: modified, kind: kind)
            }
        }
        return Array(out.values.sorted { $0.modified > $1.modified }.prefix(agentFileListCap))
    }

    /// What a folder scan lists: not code, and not lock files or other tool output that changes by itself.
    static func isDocument(_ url: URL, kind: FilePreview.Kind) -> Bool {
        let ext = url.pathExtension.lowercased()
        switch kind {
        case .html, .markdown, .image, .pdf, .file: return true
        case .text:
            let name = url.lastPathComponent.lowercased()
            if name.hasSuffix("-lock.json") || name == "package.json" || name.hasPrefix("tsconfig") { return false }
            return ["txt", "csv", "tsv", "json", "log", "rtf", "tex"].contains(ext)
        }
    }
}
