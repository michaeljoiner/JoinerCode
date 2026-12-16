import Foundation
import JoinerProtocol

/// Claude asks "Is this a project you created or one you trust?" the first time it opens a folder,
/// and every new worktree is a new folder. A worktree of a project the user already trusts in that
/// account is answered Yes automatically; anything else becomes an attention the user answers.
///
/// Keys go in one at a time, chosen from the selection on screen, and only once the menu has had a
/// moment to draw: Down and Return sent together the instant it appeared were lost (Nov 4: two
/// coordinator-spawned agents sat on the menu for 40 minutes with no card to answer). An automatic
/// Yes that doesn't take becomes the usual card, so the phone and the Reader can answer it.
extension Daemon {
    /// Down arrow then Return: the menu opens on "No, exit", "Yes, I trust this folder" is second.
    /// Used when the screen can't be read.
    static let trustYesKeys = "\u{1b}[B\r"
    static let trustNoKeys = "\r"
    /// How long the menu gets to draw before the automatic answer, and how long that answer gets
    /// to take before it's tried again or handed to the person.
    static let trustSettle: TimeInterval = 0.8
    static let trustCheck: TimeInterval = 2.5

    func trustScan(_ l: LiveSession, _ chunk: Data) {
        guard let s = sessions[l.id], s.harnessID == "claude", s.state == .starting || s.state == .ready else { return }
        var st = status.sessions[l.id, default: SessionStatusState()]
        guard !st.trustHandled else { return }
        st.startupText += Self.screenWords(chunk)
        // screenWords is printable ASCII only, so utf8.count is the character count (and O(1)).
        if st.startupText.utf8.count > 4000 { st.startupText = String(st.startupText.utf8.suffix(2000)) ?? "" }
        // Only the folder trust question. Claude's `--add-dir` question ("Is this a directory you created
        // or one you trust?") is a different menu ("Yes, add it"), which PromptSync reads off the screen.
        let prompted = st.startupText.contains("Itrustthisfolder") || st.startupText.contains("projectyoucreatedoroneyoutrust?")
        if prompted { st.trustHandled = true; st.startupText = "" }
        status.sessions[l.id] = st
        guard prompted else { return }

        if s.worktree != nil, let project = projects[s.projectID], claudeTrusts(project.rootPath, session: s) {
            log("session \(s.id): trusting worktree of trusted project \(project.name)")
            let sid = s.id
            queue.asyncAfter(deadline: .now() + Self.trustSettle) { [weak self, weak l] in
                guard let self, let l, self.live[sid] === l else { return }
                self.autoTrust(sid, attempt: 1)
            }
            return
        }
        raiseTrustCard(s)
    }

    /// Answers Yes for a trusted project's worktree, then checks it took.
    private func autoTrust(_ sid: SessionID, attempt: Int) {
        guard let l = live[sid], !l.exited, sessions[sid] != nil else { return }
        // Already past the menu (Claude reports status only once it's running).
        if status.sessions[sid]?.sawOSC == true { return }
        let menu = trustMenu(l)
        if menu.readable, !menu.onScreen { return }
        if !config.terminalFirst || menu.yesSelected != nil {
            typePromptKeys(Self.trustKeys(yes: true, selection: menu.yesSelected), into: l, trustSelection: true)
        }
        queue.asyncAfter(deadline: .now() + Self.trustCheck) { [weak self, weak l] in
            guard let self, let l, self.live[sid] === l, !l.exited, self.status.sessions[sid]?.sawOSC != true else { return }
            let now = self.trustMenu(l)
            // Still on the menu (or can't tell): once more, then the person decides.
            guard !now.readable || now.onScreen else { return }
            if attempt < 2 { self.autoTrust(sid, attempt: attempt + 1) }
            else if let cur = self.sessions[sid] {
                self.log("session \(sid): automatic trust didn't take; asking the user")
                self.raiseTrustCard(cur)
            }
        }
    }

    func raiseTrustCard(_ s: Session) {
        if attention.values.contains(where: { $0.sessionID == s.id && isClaudeTrustCard($0) }) { return }
        let question = Attention(sessionID: s.id, kind: .permission, title: "Trust this folder?",
                                 detail: "Claude Code asks before working in \(s.cwd). It can read, edit and run files there.",
                                 options: [AttentionOption(id: "yes", label: "Trust", keystrokes: Self.trustYesKeys, isPrimary: true, role: .allow),
                                           AttentionOption(id: "no", label: "Exit", keystrokes: Self.trustNoKeys, role: .deny)])
        raise(question)
        // Answered in the terminal instead: SessionStart or OSC idle resolves it.
        status.sessions[s.id, default: SessionStatusState()].trustAttentionID = question.id
        if var cur = sessions[s.id], cur.state != .needsInput { cur.state = .needsInput; commit(cur) }
    }

    /// The trust menu as the screen shows it: whether the screen could be read, whether the menu is
    /// on it, and which option is selected (true Yes, false No, nil not known).
    func trustMenu(_ l: LiveSession) -> (readable: Bool, onScreen: Bool, yesSelected: Bool?) {
        guard let text = l.model?.screenText() else { return (false, false, nil) }
        return Self.trustMenu(screen: text)
    }

    static func trustMenu(screen text: String) -> (readable: Bool, onScreen: Bool, yesSelected: Bool?) {
        let lines = text.components(separatedBy: "\n")
        guard let yes = lines.lastIndex(where: { $0.contains("I trust this folder") }),
              let no = lines.lastIndex(where: { $0.contains("No, exit") }) else { return (true, false, nil) }
        if lines[yes].contains("❯") { return (true, true, true) }
        if lines[no].contains("❯") { return (true, true, false) }
        return (true, true, nil)
    }

    /// The keys that pick Yes (or No) from the current selection, one per entry so they can be typed
    /// apart. Without a reading, the menu is assumed to be where it opens, on "No, exit".
    static func trustKeys(yes: Bool, selection: Bool?) -> [String] {
        let onYes = selection ?? false
        if yes { return onYes ? ["\r"] : ["\u{1b}[B", "\r"] }
        return onYes ? ["\u{1b}[A", "\r"] : ["\r"]
    }

    /// The person answered the trust card: type it against what the screen shows now. Nil when
    /// done, else why not.
    func answerTrustCard(_ a: Attention, optionID: String?, by kind: ClientKind) -> String? {
        guard let l = live[a.sessionID], !l.exited else { return "session is not running" }
        let menu = trustMenu(l)
        if menu.readable, !menu.onScreen {
            resolveAttention(a.id, by: .hook)
            return "The trust question is no longer on the agent's screen."
        }
        if config.terminalFirst, menu.yesSelected == nil {
            return "Can't verify which folder trust option is selected. Check the terminal."
        }
        resolveAttention(a.id, by: kind)
        if var s = sessions[a.sessionID], s.state == .needsInput { s.state = .working; commit(s) }
        // After the bookkeeping: typed first, the card going and the state changing counted as the
        // prompt changing, and the Return that follows the arrow was dropped (the cursor moved to
        // "Yes, I trust this folder" and stayed there).
        typePromptKeys(Self.trustKeys(yes: optionID != "no", selection: menu.yesSelected), into: l,
                       trustSelection: optionID != "no")
        return nil
    }

    /// The account's Claude config file (`~/.claude.json` for the default account).
    func claudeConfigFile(_ session: Session) -> URL {
        let configDir = session.accountID.flatMap { accounts[$0]?.configDir }
        return configDir.map { URL(fileURLWithPath: $0).appending(path: ".claude.json") }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude.json")
    }

    /// Marks a trusted project's worktree as trusted in the account's Claude config before Claude
    /// starts there, so the trust question never comes up. Claude looks only at a git checkout's own
    /// folder (a worktree inside a trusted project still asks), and accepting the question doesn't
    /// save the worktree's path, so every new worktree and every relaunch asked again. The typed answer
    /// in `trustScan` stays as the fallback.
    func pretrustWorktree(_ session: Session) {
        guard session.harnessID == "claude", let wt = session.worktree?.path,
              let project = projects[session.projectID], claudeTrusts(project.rootPath, session: session) else { return }
        let file = claudeConfigFile(session)
        if let problem = Self.addClaudeTrust(paths: Self.trustPaths(for: wt), configFile: file) {
            log("session \(session.id): couldn't pre-trust worktree: \(problem)")
        }
    }

    /// The path as given and as Claude resolves it (symlinks followed).
    static func trustPaths(for path: String) -> [String] {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        let real = URL(fileURLWithPath: std).resolvingSymlinksInPath().path
        return std == real ? [std] : [std, real]
    }

    /// Sets `projects[path].hasTrustDialogAccepted = true` for each path not already trusted, keeping
    /// everything else in the file. Writes a temp file with the original's permissions and renames it
    /// over, so a running Claude never reads half a file. Nil on success (or nothing to do).
    /// Claude rewrites this file all the time, so the edit is made as late as possible and the file
    /// is read again just before the swap: if Claude wrote it meanwhile, the edit starts over (its
    /// change would be lost otherwise).
    static func addClaudeTrust(paths: [String], configFile: URL) -> String? {
        var why: String?
        for _ in 0..<3 {
            switch addClaudeTrustOnce(paths: paths, configFile: configFile) {
            case .done: return nil
            case .failed(let e): return e
            case .raced: why = "\(configFile.lastPathComponent) kept changing"
            }
        }
        return why
    }

    private enum TrustWrite { case done, failed(String), raced }

    private static func addClaudeTrustOnce(paths: [String], configFile: URL) -> TrustWrite {
        let target = configFile.resolvingSymlinksInPath()
        guard let data = try? Data(contentsOf: target) else { return .failed("can't read \(target.lastPathComponent)") }
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failed("\(target.lastPathComponent) isn't a JSON object")
        }
        var projects = obj["projects"] as? [String: Any] ?? [:]
        var changed = false
        for p in paths {
            var entry = projects[p] as? [String: Any] ?? [:]
            if entry["hasTrustDialogAccepted"] as? Bool == true { continue }
            entry["hasTrustDialogAccepted"] = true
            projects[p] = entry
            changed = true
        }
        guard changed else { return .done }
        obj["projects"] = projects
        guard let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .withoutEscapingSlashes]) else {
            return .failed("couldn't encode the config")
        }
        let mode = ((try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        let tmp = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).joiner-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tmp.path, contents: out, attributes: [.posixPermissions: mode]) else {
            return .failed("couldn't write a temp file next to \(target.lastPathComponent)")
        }
        guard (try? Data(contentsOf: target)) == data else {
            try? FileManager.default.removeItem(at: tmp)
            return .raced
        }
        if rename(tmp.path, target.path) != 0 {
            let e = errno
            try? FileManager.default.removeItem(at: tmp)
            return .failed("rename failed (errno \(e))")
        }
        return .done
    }

    /// True when the account's Claude config marks `path` (or a parent of it) as trusted.
    func claudeTrusts(_ path: String, session: Session) -> Bool {
        let file = claudeConfigFile(session)
        guard let data = try? Data(contentsOf: file),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let projects = obj["projects"] as? [String: Any] else { return false }
        var p = URL(fileURLWithPath: path).standardizedFileURL.path
        while true {
            if let entry = projects[p] as? [String: Any], entry["hasTrustDialogAccepted"] as? Bool == true { return true }
            let parent = (p as NSString).deletingLastPathComponent
            if parent == p || parent.isEmpty { return false }
            p = parent
        }
    }

    /// Printable text of a PTY chunk with escape sequences and whitespace removed (cursor moves
    /// stand in for spaces in Claude's UI, so matching ignores spacing).
    static func screenWords(_ chunk: Data) -> String {
        chunk.withUnsafeBytes { raw in screenWords(raw.bindMemory(to: UInt8.self)) }
    }

    private static func screenWords(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        var out = String.UnicodeScalarView()
        var j = 0
        while j < bytes.count {
            let b = bytes[j]
            if b == 0x1B {
                j += 1
                guard j < bytes.count else { break }
                if bytes[j] == UInt8(ascii: "[") {
                    j += 1
                    while j < bytes.count, !(0x40...0x7E).contains(bytes[j]) { j += 1 }
                    j += 1
                } else if bytes[j] == UInt8(ascii: "]") {
                    while j < bytes.count, bytes[j] != 0x07, !(bytes[j] == 0x1B && j + 1 < bytes.count && bytes[j + 1] == UInt8(ascii: "\\")) { j += 1 }
                    j += bytes.indices.contains(j) && bytes[j] == 0x1B ? 2 : 1
                } else { j += 1 }
                continue
            }
            if b > 0x20 && b < 0x7F { out.append(Unicode.Scalar(b)) }
            j += 1
        }
        return String(out)
    }
}
