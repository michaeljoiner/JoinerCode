import Foundation

/// Stable element refs (`e12`) for one document. Refs map to a DOM backend node id and are never reused,
/// so an old ref either still points at the same node or is reported as stale.
public struct RefTable: Sendable, Equatable {
    public private(set) var byNode: [Int: Int] = [:]
    public private(set) var nodeByRef: [Int: Int] = [:]
    private var next = 1
    public init() {}

    public mutating func ref(for node: Int) -> Int {
        if let r = byNode[node] { return r }
        let r = next
        next += 1
        byNode[node] = r
        nodeByRef[r] = node
        return r
    }

    /// Forget every mapping (new document) without reusing numbers.
    public mutating func invalidate() { byNode = [:]; nodeByRef = [:] }

    public func node(forRef text: String) -> Int? {
        var t = text.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasPrefix("[ref=") { t = String(t.dropFirst(5).dropLast()) }
        if t.hasPrefix("e") { t.removeFirst() }
        guard let n = Int(t) else { return nil }
        return nodeByRef[n]
    }
}

/// Which DOM nodes to leave out of snapshots because a human cannot see them.
public struct HiddenNodes: Sendable, Equatable {
    /// Leave out just this node (zero size or off-screen); its children are judged on their own.
    public var skip: Set<Int> = []
    /// Leave out this node and everything under it (opacity 0).
    public var skipTree: Set<Int> = []
    public init(skip: Set<Int> = [], skipTree: Set<Int> = []) { self.skip = skip; self.skipTree = skipTree }

    /// Reads a `DOMSnapshot.captureSnapshot` result requested with computedStyles ["opacity"].
    public static func from(domSnapshot snap: JSONObject) -> HiddenNodes {
        var out = HiddenNodes()
        let strings = snap.stringArray("strings")
        for doc in snap.array("documents") {
            guard let nodes = doc.object("nodes"), let layout = doc.object("layout") else { continue }
            let parents = nodes.rawArray("parentIndex").map { ($0 as? NSNumber)?.intValue ?? -1 }
            let backend = nodes.rawArray("backendNodeId").map { ($0 as? NSNumber)?.intValue ?? 0 }
            let layoutNodes = layout.rawArray("nodeIndex").map { ($0 as? NSNumber)?.intValue ?? -1 }
            let bounds = layout.rawArray("bounds").map { ($0 as? [Any])?.map { ($0 as? NSNumber)?.doubleValue ?? 0 } ?? [] }
            let styles = layout.rawArray("styles").map { ($0 as? [Any])?.map { ($0 as? NSNumber)?.intValue ?? -1 } ?? [] }
            var transparent = Set<Int>()
            for (li, ni) in layoutNodes.enumerated() where ni >= 0 && ni < backend.count {
                let id = backend[ni]
                if li < bounds.count, bounds[li].count == 4 {
                    let b = bounds[li]
                    if b[2] <= 0 || b[3] <= 0 || b[0] + b[2] <= 0 || b[1] + b[3] <= 0 { out.skip.insert(id) }
                }
                if li < styles.count, let first = styles[li].first, first >= 0, first < strings.count,
                   let o = Double(strings[first]), o == 0 {
                    transparent.insert(ni)
                    out.skipTree.insert(id)
                }
            }
            // Descendants of an opacity 0 node are hidden too.
            if !transparent.isEmpty {
                for ni in 0..<backend.count where ni < parents.count {
                    var p = parents[ni]
                    var depth = 0
                    while p >= 0 && depth < 200 {
                        if transparent.contains(p) { out.skipTree.insert(backend[ni]); break }
                        p = p < parents.count ? parents[p] : -1
                        depth += 1
                    }
                }
            }
        }
        return out
    }
}

public struct SnapshotOptions: Sendable {
    public var interactiveOnly = false
    public var scopeBackendNode: Int?
    public var maxChars = 15_000
    /// `detail: full`: names, values, text and link URLs are cut much later.
    public var full = false
    public init(interactiveOnly: Bool = false, scopeBackendNode: Int? = nil, maxChars: Int = 15_000, full: Bool = false) {
        self.interactiveOnly = interactiveOnly; self.scopeBackendNode = scopeBackendNode; self.maxChars = maxChars; self.full = full
    }

    /// Default size cap for each detail level.
    public static func defaultMaxChars(full: Bool) -> Int { full ? 60_000 : 15_000 }

    var textLimit: Int { full ? 1_000 : 200 }
    var nameLimit: Int { full ? 400 : 120 }
    var valueLimit: Int { full ? 400 : 80 }
    var urlLimit: Int { full ? 400 : 90 }
}

public enum SnapshotRenderer {
    static let interactive: Set<String> = [
        "button", "link", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "slider", "spinbutton",
        "menuitem", "menuitemcheckbox", "menuitemradio", "tab", "option", "listbox", "treeitem", "textarea",
        "disclosuretriangle", "popupbutton", "colorwell", "datetime", "date", "timeinput", "spinbutton",
    ]
    static let structural: Set<String> = [
        "main", "navigation", "banner", "contentinfo", "complementary", "form", "search", "region", "dialog", "alertdialog",
        "table", "row", "cell", "gridcell", "columnheader", "rowheader", "grid", "tablist", "tree", "menu", "menubar",
        "heading", "img", "image", "article", "figure", "alert", "status", "toolbar", "tabpanel",
    ]
    static let display: [String: String] = ["StaticText": "text", "RootWebArea": "document", "WebArea": "document", "image": "img"]

    struct Node {
        var id: String
        var role = ""
        var name = ""
        var value = ""
        var ignored = false
        var backend: Int?
        var children: [String] = []
        var props: [String: String] = [:]
    }

    static func parse(_ raw: [JSONObject]) -> (nodes: [String: Node], roots: [String]) {
        var nodes: [String: Node] = [:]
        var order: [String] = []
        var hasParent = Set<String>()
        for r in raw {
            guard let id = r.string("nodeId") ?? r.int("nodeId").map(String.init) else { continue }
            var n = Node(id: id)
            n.role = r.object("role")?.string("value") ?? ""
            n.name = r.object("name").flatMap(scalar) ?? ""
            n.value = r.object("value").flatMap(scalar) ?? ""
            n.ignored = r.bool("ignored") ?? false
            n.backend = r.int("backendDOMNodeId")
            n.children = r.rawArray("childIds").compactMap { ($0 as? String) ?? ($0 as? NSNumber).map { "\($0.intValue)" } }
            for p in r.array("properties") {
                if let name = p.string("name"), let v = p.object("value").flatMap(scalar) { n.props[name] = v }
            }
            for c in n.children { hasParent.insert(c) }
            nodes[id] = n
            order.append(id)
        }
        return (nodes, order.filter { !hasParent.contains($0) })
    }

    private static func scalar(_ v: JSONObject) -> String? {
        guard let x = v["value"] else { return nil }
        if let s = x as? String { return s }
        if let n = x as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : "\(n)"
        }
        return nil
    }

    private static func clean(_ s: String, limit: Int) -> String {
        var t = s.replacingOccurrences(of: "\u{00A0}", with: " ")
        t = t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        t = t.replacingOccurrences(of: "\"", with: "'")
        return t.count > limit ? String(t.prefix(limit)) + "…" : t
    }

    /// Renders the accessibility tree as compact lines: `- role "name" [ref=e3] [checked]`.
    public static func render(axNodes: [JSONObject], hidden: HiddenNodes = HiddenNodes(),
                              options: SnapshotOptions = SnapshotOptions(), refs: inout RefTable,
                              pageURL: String? = nil) -> [String] {
        let (nodes, roots) = parse(axNodes)
        var lines: [String] = []
        let origin = pageURL.flatMap { URL(string: $0) }.flatMap { u in u.scheme.flatMap { s in u.host.map { "\(s)://\($0)" + (u.port.map { ":\($0)" } ?? "") } } }

        func visit(_ id: String, depth: Int, parentName: String, force: Bool) {
            guard let n = nodes[id], depth < 80 else { return }
            if let b = n.backend, hidden.skipTree.contains(b) { return }
            let role = n.role
            func descend(_ d: Int, _ pn: String) { for c in n.children { visit(c, depth: d, parentName: pn, force: false) } }
            let lower = role.lowercased()
    
            if n.ignored || lower == "none" || lower == "presentation" || lower == "generic" && n.name.isEmpty {
                descend(depth, parentName); return
            }
            if lower == "statictext" || lower == "inlinetextbox" {
                if options.interactiveOnly { return }
                if let b = n.backend, hidden.skip.contains(b) { return }
                let t = clean(n.name, limit: options.textLimit)
                if t.isEmpty || parentName.contains(t) { return }
                lines.append(String(repeating: "  ", count: depth) + "- text \"\(t)\"")
                return
            }
            if lower == "linebreak" { return }
            if lower == "rootwebarea" || lower == "webarea" { descend(depth, ""); return }
            if let b = n.backend, hidden.skip.contains(b), !force { descend(depth, parentName); return }

            let isInteractive = interactive.contains(lower)
            let name = clean(n.name, limit: options.nameLimit)
            let emit = isInteractive || (!options.interactiveOnly && (!name.isEmpty || structural.contains(lower)))
            if !emit { descend(depth, parentName); return }

            var line = String(repeating: "  ", count: options.interactiveOnly ? 0 : depth) + "- " + (display[role] ?? role)
            if !name.isEmpty { line += " \"\(name)\"" }
            if let b = n.backend { line += " [ref=e\(refs.ref(for: b))]" }
            for key in ["checked", "pressed", "selected", "expanded"] {
                if let v = n.props[key], v != "false" { line += v == "true" ? " [\(key)]" : " [\(key)=\(v)]" }
                else if key == "expanded", n.props[key] == "false" { line += " [collapsed]" }
            }
            for key in ["disabled", "required", "readonly"] where n.props[key] == "true" { line += " [\(key)]" }
            if let inv = n.props["invalid"], inv != "false" { line += " [invalid]" }
            if let lvl = n.props["level"], lower == "heading" { line += " [level=\(lvl)]" }
            if ["textbox", "searchbox", "combobox", "slider", "spinbutton", "textarea"].contains(lower), !n.value.isEmpty {
                line += " [value=\"\(clean(n.value, limit: options.valueLimit))\"]"
            }
            if lower == "link", let u = n.props["url"], !u.isEmpty {
                var shown = u
                if let origin, u.hasPrefix(origin) { shown = String(u.dropFirst(origin.count)); if shown.isEmpty { shown = "/" } }
                line += " [url=\(shown.count > options.urlLimit ? String(shown.prefix(options.urlLimit)) + "…" : shown)]"
            }
            lines.append(line)
            // Text inside a named control only repeats its name; the parentName check drops it.
            for c in n.children { visit(c, depth: depth + 1, parentName: name, force: false) }
        }

        if let scope = options.scopeBackendNode {
            if let start = nodes.values.first(where: { $0.backend == scope }) { visit(start.id, depth: 0, parentName: "", force: true) }
        } else {
            for r in roots { visit(r, depth: 0, parentName: "", force: false) }
        }
        return lines
    }

    /// Joins lines under a character cap and says what was cut.
    public static func capped(_ lines: [String], maxChars: Int) -> String {
        var out: [String] = []
        var used = 0
        for (i, l) in lines.enumerated() {
            if used + l.count + 1 > maxChars, !out.isEmpty {
                out.append("… truncated, \(lines.count - i) more lines. Narrow with ref or selector, set interactiveOnly, or raise maxChars.")
                break
            }
            out.append(l)
            used += l.count + 1
        }
        return out.joined(separator: "\n")
    }
}

public enum SnapshotDiff {
    /// Lines added or changed, and lines removed, between two snapshots. Indentation is ignored so a moved
    /// subtree does not look like a change.
    public static func delta(old: [String], new: [String]) -> (added: [String], removed: [String]) {
        func key(_ l: String) -> String { l.trimmingCharacters(in: .whitespaces) }
        var oldCounts: [String: Int] = [:]
        for l in old { oldCounts[key(l), default: 0] += 1 }
        var added: [String] = []
        for l in new {
            let k = key(l)
            if let c = oldCounts[k], c > 0 { oldCounts[k] = c - 1 } else { added.append(k) }
        }
        var removed: [String] = []
        for l in old {
            let k = key(l)
            if let c = oldCounts[k], c > 0 { oldCounts[k] = c - 1; removed.append(k) }
        }
        return (added, removed)
    }

    public static func render(added: [String], removed: [String], total: Int, maxChars: Int) -> String {
        if added.isEmpty && removed.isEmpty { return "No changes since the last snapshot (\(total) lines)." }
        var out = ["Changes since the last snapshot (\(added.count) added or changed, \(removed.count) removed, \(total) lines now):"]
        out += added.map { "+ " + $0 }
        let shownRemoved = removed.prefix(20)
        out += shownRemoved.map { "- " + $0 }
        if removed.count > shownRemoved.count { out.append("- … \(removed.count - shownRemoved.count) more removed") }
        return SnapshotRenderer.capped(out, maxChars: maxChars)
    }
}
