import Foundation

// What an action changed on screen, so an agent doesn't have to read the whole tree again after each tap.

extension UISnapshot {
    /// Pairs of the same element in `old` and here, as indexes. Exact matches first, then a unique id, then a
    /// unique label of the same role. Repeated elements ("Delete" on every row) pair only when they also
    /// haven't moved: after a scroll the third "Delete" is another row's.
    func pairs(with old: UISnapshot) -> [(old: Int, new: Int)] {
        var out: [(old: Int, new: Int)] = []
        var openOld = Set(old.elements.indices), openNew = Set(elements.indices)
        func pass(unique: Bool, _ key: (UIElement) -> String?) {
            func index(_ list: [UIElement]) -> [String: [Int]] {
                Dictionary(grouping: list.indices.filter { key(list[$0]) != nil }) { key(list[$0]) ?? "" }
            }
            let a = index(old.elements), b = index(elements)
            for (k, news) in b {
                guard let olds = a[k] else { continue }
                if unique && (olds.count > 1 || news.count > 1) { continue }
                for (o, n) in zip(olds, news) where openOld.contains(o) && openNew.contains(n) {
                    openOld.remove(o); openNew.remove(n)
                    out.append((o, n))
                }
            }
        }
        func at(_ e: UIElement) -> String { "\(Int(e.frame.x)),\(Int(e.frame.y)),\(Int(e.frame.width)),\(Int(e.frame.height))" }
        pass(unique: false) { "\($0.role)|\($0.identifier)|\($0.label)|\(at($0))" }
        pass(unique: true) { $0.identifier.isEmpty ? nil : "\($0.role)|\($0.identifier)" }
        pass(unique: true) { $0.label.isEmpty || !$0.identifier.isEmpty ? nil : "\($0.role)|\($0.label)" }
        return out
    }

    /// This screen with the refs an agent already has for elements that are still here. New elements get
    /// numbers never used before, so an old ref can't point at something else.
    public func carryingRefs(from old: UISnapshot) -> UISnapshot {
        guard old.device == device, !old.elements.isEmpty else { return self }
        var out = self
        var next = max(old.nextRef, (old.elements.compactMap { Int($0.ref.dropFirst()) }.max() ?? 0) + 1)
        var kept: [Int: String] = [:]
        for p in pairs(with: old) { kept[p.new] = old.elements[p.old].ref }
        for i in out.elements.indices {
            if let r = kept[i] { out.elements[i].ref = r } else { out.elements[i].ref = "e\(next)"; next += 1 }
        }
        out.nextRef = next
        return out
    }

    /// The interactive elements alone, numbered from e1 (what `build(interactiveOnly: true)` returns).
    public var interactive: UISnapshot {
        UITreeBuilder.finish(elements, platform: platform, device: device, interactiveOnly: true)
    }

    /// Equal when two reads show the same screen. Digits don't count, so a running clock isn't "still changing".
    var settleKey: String {
        func plain(_ s: String) -> String { String(s.map { $0.isNumber ? "#" : $0 }) }
        return elements.map { "\($0.role)|\(plain($0.label))|\($0.identifier)|\(plain($0.value))|\($0.enabled)|\(Int($0.frame.x)),\(Int($0.frame.y)),\(Int($0.frame.width)),\(Int($0.frame.height))" }
            .joined(separator: "\n")
    }

    /// The elements without the on-screen keyboard, and whether there was one: its thirty keys aren't news.
    var withoutKeyboard: (elements: [UIElement], shown: Bool) {
        func isKey(_ e: UIElement) -> Bool {
            let r = e.role.lowercased()
            return r == "key" || r == "keyboardkey" || (e.interactive && e.label.count == 1 && e.label.first?.isLetter == true)
        }
        let keys = elements.filter { $0.isVisible && isKey($0) }
        guard keys.count >= 15, let top = keys.map(\.frame.y).min() else { return (elements, false) }
        return (elements.filter { $0.frame.y < top - 1 }, true)
    }
}

/// The difference between two reads of one screen.
public struct UIDiff: Sendable, Equatable {
    public struct Change: Sendable, Equatable {
        public var old: UIElement
        public var new: UIElement
    }
    public var added: [UIElement] = []
    public var removed: [UIElement] = []
    /// Label, value or enabled state changed.
    public var changed: [Change] = []
    public var moved = 0
    public var same = 0
    /// True when the keyboard came up, false when it went, nil when neither.
    public var keyboard: Bool?

    public init(from old: UISnapshot, to new: UISnapshot) {
        let was = old.withoutKeyboard, now = new.withoutKeyboard
        if was.shown != now.shown { keyboard = now.shown }
        var a = old, b = new
        a.elements = was.elements; b.elements = now.elements
        var seenOld = Set<Int>(), seenNew = Set<Int>()
        for p in b.pairs(with: a) {
            seenOld.insert(p.old); seenNew.insert(p.new)
            let x = a.elements[p.old], y = b.elements[p.new]
            if x.label != y.label || x.value != y.value || x.enabled != y.enabled { changed.append(Change(old: x, new: y)) }
            else if x.frame != y.frame { moved += 1 } else { same += 1 }
        }
        // Reading order, whatever order the pairs came in.
        let order = Dictionary(b.elements.enumerated().map { ($1.ref, $0) }, uniquingKeysWith: { x, _ in x })
        changed.sort { (order[$0.new.ref] ?? 0) < (order[$1.new.ref] ?? 0) }
        func worth(_ e: UIElement) -> Bool { e.isVisible && (e.interactive || !e.label.isEmpty || !e.value.isEmpty) }
        added = b.elements.indices.filter { !seenNew.contains($0) }.map { b.elements[$0] }.filter(worth)
        removed = a.elements.indices.filter { !seenOld.contains($0) }.map { a.elements[$0] }.filter(worth)
    }

    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty && moved == 0 && keyboard == nil }

    /// Mostly other elements than before.
    public var isNewScreen: Bool { added.count >= 3 && added.count > 2 * (same + moved + changed.count) }

    /// Compact text: `+` new, `~` changed, then what went. At most `maxLines` elements.
    public func render(maxLines: Int = 50) -> String {
        if isEmpty { return "Nothing changed on screen." }
        func q(_ s: String) -> String { "\"" + String(s.prefix(60)).replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ") + "\"" }
        var lines: [String] = []
        if let keyboard { lines.append(keyboard ? "The keyboard is up." : "The keyboard is gone.") }
        if isNewScreen { lines.append("New screen:") } else if !(added.isEmpty && changed.isEmpty && removed.isEmpty) { lines.append("Changed:") }
        for e in added.prefix(maxLines) { lines.append((isNewScreen ? "" : "+") + UISnapshot.line(e).dropFirst(isNewScreen ? 0 : 1)) }
        for c in changed.prefix(max(0, maxLines - added.count)) {
            var was: [String] = []
            if c.old.label != c.new.label { was.append(q(c.old.label)) }
            if c.old.value != c.new.value { was.append("value " + q(c.old.value)) }
            if c.old.enabled != c.new.enabled { was.append(c.old.enabled ? "enabled" : "disabled") }
            lines.append("~" + UISnapshot.line(c.new).dropFirst(1) + " was " + was.joined(separator: ", "))
        }
        let hidden = added.count + changed.count - maxLines
        if hidden > 0 { lines.append("... \(hidden) more; ui_tree lists them") }
        if !isNewScreen {
            // One that only got another ref (a repeated row that moved) isn't gone.
            let here = Set(added.map { "\($0.role)|\($0.identifier)|\($0.label)" })
            let gone = removed.filter { !here.contains("\($0.role)|\($0.identifier)|\($0.label)") }
            let names = gone.map { $0.label.isEmpty ? ($0.identifier.isEmpty ? $0.role : $0.identifier) : $0.label }
            if !names.isEmpty { lines.append("Gone: " + names.prefix(8).map(q).joined(separator: ", ") + (names.count > 8 ? " and \(names.count - 8) more" : "")) }
            if moved > 0 { lines.append("\(moved) moved, otherwise the same; their refs still work.") }
        }
        return lines.joined(separator: "\n")
    }
}

public struct SettleOutcome: Sendable, Equatable {
    public var snapshot: UISnapshot
    public var settled: Bool
    public var elapsed: Double
}

extension UIDriver {
    /// Reads the screen after an action until it stops changing, for at most `limit` seconds.
    ///
    /// On an emulator one read is enough: `uiautomator dump` itself waits for accessibility events to go
    /// quiet. The simulator and apksim have no such signal, so two reads in a row must agree, and a screen
    /// that still looks like `before` is given 0.8 s to react.
    public func settle(_ platform: DevicePlatform, device: String, before: UISnapshot?, limit: Double = 3) async throws -> SettleOutcome {
        let start = clock.now()
        let waitsItself = platform == .android && !ApkSim.isApkSim(device)
        let old = before?.settleKey
        var last: (key: String, snap: UISnapshot)?
        try await clock.sleep(seconds: 0.25)
        while true {
            try Task.checkCancellation()
            let snap = try await snapshot(platform, device: device, interactiveOnly: false)
            let elapsed = clock.now() - start
            if waitsItself { return SettleOutcome(snapshot: snap, settled: true, elapsed: elapsed) }
            let key = snap.settleKey
            if last?.key == key, key != old || elapsed >= 0.8 { return SettleOutcome(snapshot: snap, settled: true, elapsed: elapsed) }
            if elapsed >= limit { return SettleOutcome(snapshot: snap, settled: last?.key == key, elapsed: elapsed) }
            last = (key, snap)
            try await clock.sleep(seconds: 0.2)
        }
    }
}
