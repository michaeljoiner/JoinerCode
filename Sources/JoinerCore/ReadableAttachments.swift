import Foundation
import JoinerProtocol

/// Pictures the owner attached to a message. The Mac composer sends each attachment as its path after
/// the text (that is how the agent finds the file), escaped for a shell. Both Readers show those
/// pictures on the owner's bubble instead of the path, and leave them off the tool step where the
/// agent reads one, so they don't look like something the agent made.
public enum ReadableAttachments {
    /// Where JoinerCode keeps pasted and dropped pictures, under the Mac user's home folder
    /// (`AttachmentFolder.url` on the Mac). The phone only sees the Mac's paths, so it matches by this.
    public static let folder = "Library/Application Support/JoinerCode/attachments"
    static let marker = "/" + folder + "/"
    /// Also matches tool lines that print the folder differently (escaped, quoted).
    static let looseMarker = "JoinerCode/attachments/"
    /// The folder's end on a Windows computer (`%LOCALAPPDATA%\JoinerCode\attachments`), compared
    /// lowercased with every slash turned forward.
    static let windowsMarker = "/joinercode/attachments/"
    /// Tool lines from a Windows computer: one backslash, or two where JSON or a shell escaped it.
    static let looseWindowsMarkers = [#"joinercode\attachments\"#, #"joinercode\\attachments\\"#, "joinercode/attachments/"]

    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"]

    /// An owner message as shown: its text without the attachment paths, and those paths (unescaped,
    /// in order, each once).
    public struct Split: Sendable, Hashable {
        public var text: String
        public var paths: [String]
        public init(text: String, paths: [String]) { self.text = text; self.paths = paths }
    }

    /// A path escaped the way a file dropped on a terminal is, so the agent reads it as one path.
    /// Phones put an uploaded attachment's path after the message text this way.
    public static func escaped(_ path: String) -> String {
        var out = ""
        for ch in path {
            if " ()[]{}<>\"'`!#$&;|*?\\\t~".contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    /// Inside JoinerCode's attachments folder: on a Mac (`/Users/me/Library/Application Support/...`)
    /// or on a Windows computer (`C:\Users\me\AppData\Local\JoinerCode\attachments\x.png`, either slash).
    public static func isAttachment(_ path: String) -> Bool {
        if path.hasPrefix("/") { return path.contains(marker) }
        guard isDrivePath(path) else { return false }
        return path.lowercased().replacingOccurrences(of: "\\", with: "/").contains(windowsMarker)
    }

    /// `C:\x` or `C:/x`: a Windows path with a drive letter.
    public static func isDrivePath(_ path: String) -> Bool {
        var it = path.makeIterator()
        guard let d = it.next(), d.isASCII, d.isLetter, it.next() == ":", let sep = it.next() else { return false }
        return sep == "\\" || sep == "/"
    }

    /// An absolute path on a Mac or on Windows.
    static func isAbsolute(_ path: String) -> Bool { path.hasPrefix("/") || isDrivePath(path) }

    public static func isImage(_ path: String) -> Bool {
        // The last component after either slash, so a dot in a Windows folder name doesn't count.
        let name = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last ?? ""
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return imageExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// The pictures in an owner message: image paths in the attachments folder wherever they are, and
    /// any absolute image path among the paths that end the message (where the composer puts them).
    /// Paths may be shell escaped (`Application\ Support`), quoted or plain. Windows drive paths
    /// (`C:\Users\me\...\x.png`) count the same way. Other paths stay text.
    public static func split(_ text: String) -> Split {
        guard text.contains("/") || text.contains(":") else { return Split(text: text, paths: []) }
        let chars = Array(text)
        var tokens: [Token] = []
        var i = 0
        while i < chars.count {
            if i == 0 || chars[i - 1].isWhitespace, let t = token(chars, at: i) {
                tokens.append(t)
                i = max(t.range.upperBound, i + 1)
            } else {
                i += 1
            }
        }
        guard !tokens.isEmpty else { return Split(text: text, paths: []) }
        // The paths that end the message: nothing but whitespace between them and the end.
        var tail = chars.count
        var trailing = Set<Int>()
        for (k, t) in tokens.enumerated().reversed() {
            guard chars[t.range.upperBound..<tail].allSatisfy(\.isWhitespace) else { break }
            trailing.insert(k)
            tail = t.range.lowerBound
        }
        var kept: [Range<Int>] = []
        var paths: [String] = []
        for (k, t) in tokens.enumerated() where t.image && (isAttachment(t.path) || trailing.contains(k)) {
            kept.append(t.range)
            if !paths.contains(t.path) { paths.append(t.path) }
        }
        guard !kept.isEmpty else { return Split(text: text, paths: []) }
        return Split(text: removing(kept, from: chars), paths: paths)
    }

    /// The image paths `split` finds in each owner message, for matching a later tool step.
    public static func ownerImages(in turns: [ReadableTurn]) -> Set<String> {
        var out = Set<String>()
        for t in turns where t.kind == .owner || (t.kind == .event && t.event?.style == .command) {
            out.formUnion(split(t.text).paths)
        }
        return out
    }

    /// A tool step that read one of the owner's pictures: a file in the attachments folder, or a path
    /// an owner message attached (`owned`).
    public static func readsOwnerImage(_ t: ReadableTurn, owned: Set<String> = []) -> Bool {
        guard t.kind == .tool else { return false }
        if let p = t.call?.path, isAttachment(p) || owned.contains(p) { return true }
        return [t.call?.path, t.call?.input, t.text].contains { s in
            guard let s else { return false }
            if s.contains(looseMarker) { return true }
            let lower = s.lowercased()
            return looseWindowsMarkers.contains { lower.contains($0) }
        }
    }

    /// The step without the pictures it read back from the owner's message (they show on the bubble).
    public static func hidingOwnerImages(_ t: ReadableTurn, owned: Set<String> = []) -> ReadableTurn {
        guard t.images?.isEmpty == false, readsOwnerImage(t, owned: owned) else { return t }
        var out = t
        out.images = nil
        return out
    }

    /// For a Reader that can't open the Mac's files (the phone): the transcript image a tool step got
    /// back when it read each owner picture, by path.
    public static func readImages(_ turns: [ReadableTurn], owned: Set<String>) -> [String: ReadableImage] {
        var out: [String: ReadableImage] = [:]
        for t in turns where t.kind == .tool {
            guard let p = t.call?.path, owned.contains(p), out[p] == nil, let image = t.images?.first else { continue }
            out[p] = image
        }
        return out
    }

    // MARK: Scanning

    struct Token {
        var range: Range<Int>
        var path: String
        var image: Bool
    }

    private static let closing: Set<Character> = [".", ",", ";", ":", "!", "?", ")"]

    /// A drive path (`C:\` or `C:/`) starts at `i`.
    static func drive(_ c: [Character], at i: Int) -> Bool {
        i + 2 < c.count && c[i].isASCII && c[i].isLetter && c[i + 1] == ":" && (c[i + 2] == "\\" || c[i + 2] == "/")
    }

    /// An absolute path starting at `i`: quoted, or running to the first unescaped whitespace. A plain
    /// path into the attachments folder may hold spaces ("Application Support", "C:\Users\Jane Doe").
    static func token(_ c: [Character], at i: Int) -> Token? {
        if c[i] == "\"" || c[i] == "'" {
            let q = c[i]
            guard i + 1 < c.count, c[i + 1] == "/" || drive(c, at: i + 1),
                  let end = c[(i + 1)...].firstIndex(of: q), end > i + 2 else { return nil }
            let path = String(c[(i + 1)..<end])
            guard !path.contains("\n") else { return nil }
            return Token(range: i..<(end + 1), path: path, image: isImage(path))
        }
        let windows = drive(c, at: i)
        guard windows || (c[i] == "/" && i + 1 < c.count && !c[i + 1].isWhitespace) else { return nil }
        var path = ""
        var j = i
        while j < c.count, !c[j].isWhitespace {
            if windows {
                // A backslash separates folders. Shell escaping doubles it (`\\`) and puts one before a
                // space; both come back to what they stand for.
                if c[j] == "\\", j + 1 < c.count, c[j + 1] == "\\" || c[j + 1] == " " { path.append(c[j + 1]); j += 2 }
                else { path.append(c[j]); j += 1 }
            } else if c[j] == "\\", j + 1 < c.count { path.append(c[j + 1]); j += 2 } else { path.append(c[j]); j += 1 }
        }
        if let t = image(path, range: i..<j) { return t }
        // Plain spaces: take a few more words on the line while they lead into the attachments folder.
        let plain = Token(range: i..<j, path: path, image: false)
        // A Windows path may have a space in the user name (`C:\Users\Jane Doe\AppData\...`).
        let leadsIn: (String) -> Bool = windows ? { _ in true } : { $0.contains(marker) }
        guard windows || path.hasSuffix("/Library/Application") || path.contains(marker) else { return plain }
        var longer = path
        var k = j
        for _ in 0..<8 {
            guard k < c.count, c[k] == " " else { break }
            var m = k + 1
            var word = ""
            while m < c.count, !c[m].isWhitespace { word.append(c[m]); m += 1 }
            guard !word.isEmpty else { break }
            longer += " " + word
            guard leadsIn(longer) else { break }
            if let t = image(longer, range: i..<m), !windows || isAttachment(t.path) { return t }
            k = m
        }
        return plain
    }

    /// `path` as an image token, after leaving off closing punctuation a sentence put after it.
    private static func image(_ path: String, range: Range<Int>) -> Token? {
        var p = path
        var end = range.upperBound
        while true {
            if isImage(p) { return Token(range: range.lowerBound..<end, path: p, image: true) }
            guard let last = p.last, closing.contains(last) else { return nil }
            p.removeLast()
            end -= 1
        }
    }

    /// The text without `ranges` (in order, not overlapping), each with the spaces before it (or after
    /// it, at the start of a line), trimmed.
    static func removing(_ ranges: [Range<Int>], from c: [Character]) -> String {
        var drop = [Bool](repeating: false, count: c.count)
        for r in ranges {
            for x in r { drop[x] = true }
            var b = r.lowerBound - 1
            while b >= 0, c[b] == " " || c[b] == "\t", !drop[b] { drop[b] = true; b -= 1 }
            if b < 0 || c[b] == "\n" {
                // Nothing before it on its line: take the spaces after it instead.
                var a = r.upperBound
                while a < c.count, c[a] == " " || c[a] == "\t" { drop[a] = true; a += 1 }
            }
        }
        var out = ""
        for (x, ch) in c.enumerated() where !drop[x] { out.append(ch) }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
