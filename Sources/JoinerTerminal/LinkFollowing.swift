import Foundation
import JoinerProtocol

/// What asking about a click came to.
public enum LinkAnswer: Sendable {
    case target(LinkTarget)
    /// There is no link there.
    case nothing
    /// Nobody to ask: an older daemon, or no connection.
    case unavailable
}

public typealias LinkResolving = @MainActor (LinkTap) async -> LinkAnswer

/// Turns grid positions into what the daemon takes, and its answers into what the app opens.
enum LinkFollowing {
    /// The rows around a cell, and the character in it. Nil outside the screen.
    static func tap(rows: [String], row: Int, column: Int) -> LinkTap? {
        guard rows.indices.contains(row), column >= 0 else { return nil }
        let first = max(0, row - LinkTap.context), last = min(rows.count - 1, row + LinkTap.context)
        var cell = 0, offset = 0
        for c in rows[row] {
            let width = TerminalHints.cellWidth(of: Substring(String(c)))
            if cell + max(1, width) > column { break }
            cell += max(1, width)
            offset += c.utf16.count
        }
        return LinkTap(rows: Array(rows[first...last]), row: row - first, offset: offset)
    }

    /// The address is written on these rows, perhaps wrapped.
    static func isVisible(_ address: String, in rows: [String]) -> Bool {
        func squeezed(_ s: String) -> String { s.filter { !$0.isWhitespace && !("\u{2500}"..."\u{257F}").contains($0) } }
        let a = squeezed(address)
        return !a.isEmpty && squeezed(rows.joined()).contains(a)
    }

    static func opens(_ t: LinkTarget) -> LinkOpener.Target? {
        switch t.kind {
        case .web, .local: t.url.flatMap(URL.init(string:)).map { LinkOpener.Target(url: $0) }
        case .file, .folder: t.path.map { LinkOpener.Target(url: URL(fileURLWithPath: $0), line: t.line, column: t.column) }
        case .missing: nil
        }
    }
}
