import Foundation
import JoinerProtocol

/// A project's verify recipe: how to build, launch and reach each screen of its app, so an agent can
/// check its own work before saying it's done, and the next agent doesn't have to work it out again.
/// It lives in the repo at `.joiner/verify.md` (beside `.joiner/remote-sync`), checked in, and every
/// harness reads the same file. Agents keep it current through the `verify_recipe` tool.
public enum VerifyRecipe {
    public static let relativePath = ".joiner/verify.md"
    /// Bigger than any real recipe; stops a runaway save.
    static let maxBytes = 64 * 1024

    /// The parts of a recipe, as `add` names them.
    public enum Section: String, CaseIterable, Sendable {
        case build, account, screens, checks, notes

        var heading: String {
            switch self {
            case .build: "## Build and launch"
            case .account: "## Test account and data"
            case .screens: "## Screens"
            case .checks: "## Before saying done"
            case .notes: "## Notes"
            }
        }
    }

    static let placeholder = "- (not written yet)"

    public static let template = """
    # Verify recipe

    How to check this app before saying a change is done. Agents keep it current: when a step is wrong \
    or you find a quicker way to a screen, fix it here (the verify_recipe tool, or edit this file).

    ## Build and launch
    How to build and start the app on a simulator or emulator: scheme or Gradle task, bundle id or package.
    \(placeholder)

    ## Test account and data
    A test login and how to get the app into a known state (seed data, debug launch arguments). No real passwords.
    \(placeholder)

    ## Screens
    How to open each screen directly: a deep link, a debug launch argument, or the taps from launch.
    \(placeholder)

    ## Before saying done
    What to look at every time: the screens you changed, light and dark, a small phone.
    \(placeholder)

    ## Notes
    \(placeholder)

    """

    public static func url(root: String) -> URL {
        URL(fileURLWithPath: root).appendingPathComponent(relativePath)
    }

    public static func read(root: String) -> String? {
        try? String(contentsOf: url(root: root), encoding: .utf8)
    }

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case empty, tooBig, notARecipe, write(String)
        public var description: String {
            switch self {
            case .empty: "content is empty."
            case .tooBig: "The recipe is over 64 KB. Keep it to steps and routes; link to longer docs."
            case .notARecipe: "content should be the whole recipe, starting with a # heading. Use action add to append one line."
            case .write(let why): "Couldn't write \(relativePath): \(why)"
            }
        }
    }

    /// Replaces the whole recipe.
    public static func save(root: String, content: String) throws(Failure) {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw .empty }
        guard text.hasPrefix("#") else { throw .notARecipe }
        guard text.utf8.count <= maxBytes else { throw .tooBig }
        try write(root: root, text + "\n")
    }

    /// Adds one line to a section, starting from the template when there's no recipe yet. Returns
    /// false when the line was already there.
    @discardableResult
    public static func add(root: String, section: Section, entry: String) throws(Failure) -> Bool {
        let old = read(root: root) ?? template
        guard let new = adding(entry, to: section, in: old) else { return false }
        guard new.utf8.count <= maxBytes else { throw .tooBig }
        try write(root: root, new)
        return true
    }

    /// `text` with `entry` as a bullet at the end of `section` (the section is added if missing).
    /// Nil when the same line is already in that section. The template's placeholder goes once a real
    /// line arrives.
    public static func adding(_ entry: String, to section: Section, in text: String) -> String? {
        let clean = entry.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        let body = clean.hasPrefix("- ") ? String(clean.dropFirst(2)) : clean
        guard !body.isEmpty else { return nil }
        let bullet = "- " + body
        var lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(section.heading) == .orderedSame }) else {
            while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
            return (lines + ["", section.heading, bullet, ""]).joined(separator: "\n")
        }
        let end = lines[(start + 1)...].firstIndex { $0.hasPrefix("## ") || $0.hasPrefix("# ") } ?? lines.count
        let key = { (s: String) in s.trimmingCharacters(in: .whitespaces).lowercased() }
        if lines[(start + 1)..<end].contains(where: { key($0) == key(bullet) }) { return nil }
        if let p = lines[(start + 1)..<end].firstIndex(where: { key($0) == key(placeholder) }) {
            lines[p] = bullet
            return lines.joined(separator: "\n")
        }
        // After the section's last non-blank line.
        var at = end
        while at > start + 1, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
        lines.insert(bullet, at: at)
        return lines.joined(separator: "\n")
    }

    private static func write(root: String, _ text: String) throws(Failure) {
        let u = url(root: root)
        do {
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: u, options: .atomic)
        } catch { throw .write(error.localizedDescription) }
    }

    /// Whether `root` holds a phone app, where a recipe pays off.
    public static func isAppProject(root: String) -> Bool {
        switch ProjectKindDetector.detect(URL(fileURLWithPath: root)) {
        case .ios, .android, .iosAndAndroid, .mixed: true
        case .mac, .web, .other: false
        }
    }

    /// The line added to an agent's instructions in a phone-app project. Empty elsewhere.
    public static func instructionHint(root: String) -> String {
        guard isAppProject(root: root) else { return "" }
        if read(root: root) != nil {
            return " This app has a verify recipe at \(relativePath): how to build, launch and reach each screen. "
                + "Follow it to check app changes on a simulator or emulator before you say they're done. When a step is wrong "
                + "or you find a quicker way to a screen, fix it with the verify_recipe tool."
        }
        return " This app has no verify recipe yet (\(relativePath)). The first time you build and check it, write one with "
            + "the verify_recipe tool: how to build and launch, a test account, and how to open each screen."
    }
}
