import Foundation
import JoinerProtocol
import JoinerCore

/// What a lookup for a Showcase page by id found.
enum ShowcaseLookup {
    case found(SavedPage)
    case deleted
    case failed(String)
}

extension Computer {
    /// The page with this id: from the list the store keeps, else from the computer, else from the copy of
    /// the list kept on this iPhone when the computer is out of reach.
    func showcasePage(id: String) async -> ShowcaseLookup {
        if let page = store.pages?.first(where: { $0.id == id }) { return .found(page) }
        do {
            let list = try await store.loadPages(again: true)
            if let page = list.first(where: { $0.id == id }) { return .found(page) }
            return .deleted
        } catch {
            let cache = pageCache
            let kept = await Task.detached { cache.list() }.value
            if let page = kept.first(where: { $0.id == id }) { return .found(page) }
            return .failed(error.localizedDescription)
        }
    }
}

/// When each computer's Showcase was last opened here, for the "new" dot. Per computer, on this iPhone.
enum ShowcaseSeen {
    private static func key(_ computerID: String) -> String { "showcase.seen.\(computerID)" }

    static func date(_ computerID: String) -> Date? {
        let t = UserDefaults.standard.double(forKey: key(computerID))
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    static func set(_ computerID: String, to date: Date) {
        UserDefaults.standard.set(date.timeIntervalSince1970, forKey: key(computerID))
    }
}
