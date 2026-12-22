import Foundation

/// One flattened, ref-addressable element of a UI snapshot (either platform).
public struct UIElement: Sendable, Equatable {
    public var ref: String
    public var role: String
    public var label: String
    public var identifier: String
    public var value: String
    public var frame: UIFrame
    public var enabled: Bool
    public var interactive: Bool
    /// A password field, as the platform reports it.
    public var secure = false

    public var center: (x: Double, y: Double) { frame.center }
    /// An element with no area cannot be seen or tapped.
    public var isVisible: Bool { frame.width > 0 && frame.height > 0 }
}

/// How an agent names an element: a ref from the last `ui_tree`, an accessibility id, or visible text.
public struct UIQuery: Sendable, Equatable {
    public var ref: String?
    public var id: String?
    public var label: String?
    public init(ref: String? = nil, id: String? = nil, label: String? = nil) { self.ref = ref; self.id = id; self.label = label }
    public var isEmpty: Bool { (ref ?? "").isEmpty && (id ?? "").isEmpty && (label ?? "").isEmpty }
    public var description: String {
        if let r = ref, !r.isEmpty { return "ref \(r)" }
        if let i = id, !i.isEmpty { return "id \"\(i)\"" }
        return "label \"\(label ?? "")\""
    }
}

public struct UISnapshot: Sendable, Equatable {
    public var platform: DevicePlatform
    public var device: String
    /// Short content hash. Equal versions mean the screen did not change between two snapshots.
    public var version: String
    /// Every element that passed the filter, in document order. Refs are `e1...eN` over this list.
    public var elements: [UIElement]
    public var interactiveOnly: Bool
    /// The first ref number not used yet (`carryingRefs`); 0 for a snapshot numbered from e1.
    var nextRef = 0

    public static let empty = UISnapshot(platform: .ios, device: "", version: "empty", elements: [], interactiveOnly: false)

    public func element(ref: String) -> UIElement? { elements.first { $0.ref == ref } }

    /// Elements matching the query, best match first. Id matches are exact (or the part after `/` on Android).
    /// Label matches try exact, then case-insensitive equality, then case-insensitive containment.
    public func matches(_ q: UIQuery) -> [UIElement] {
        if let r = q.ref, !r.isEmpty { return element(ref: r).map { [$0] } ?? [] }
        if let id = q.id, !id.isEmpty {
            return elements.filter { $0.identifier == id || $0.identifier.hasSuffix("/" + id) }
        }
        guard let label = q.label, !label.isEmpty else { return [] }
        func texts(_ e: UIElement) -> [String] { [e.label, e.value].filter { !$0.isEmpty } }
        let exact = elements.filter { texts($0).contains(label) }
        if !exact.isEmpty { return exact }
        let lower = label.lowercased()
        let ci = elements.filter { texts($0).contains { $0.lowercased() == lower } }
        if !ci.isEmpty { return ci }
        return elements.filter { texts($0).contains { $0.lowercased().contains(lower) } }
    }

    /// The element a tap should hit: prefers visible, enabled, interactive matches.
    public func best(_ q: UIQuery) -> (element: UIElement, candidates: Int)? {
        let m = matches(q)
        guard !m.isEmpty else { return nil }
        let ranked = m.sorted { score($0) > score($1) }
        return (ranked[0], m.count)
    }

    private func score(_ e: UIElement) -> Int { (e.isVisible ? 4 : 0) + (e.enabled ? 2 : 0) + (e.interactive ? 1 : 0) }

    /// True when some match is on screen (non-empty frame).
    public func isVisible(_ q: UIQuery) -> Bool { matches(q).contains { $0.isVisible } }

    /// `- <role> "<label>" [id=<identifier>] [ref=eN] (x,y,w,h)`, capped at `maxNodes` lines.
    public func render(maxNodes: Int) -> String {
        var lines = [header(shown: min(maxNodes, elements.count))]
        if elements.isEmpty { return lines[0] + "\n(no elements; the app may still be loading, or the screen shows only a system overlay)" }
        for e in elements.prefix(maxNodes) { lines.append(Self.line(e)) }
        if elements.count > maxNodes {
            lines.append("... \(elements.count - maxNodes) more elements omitted (raise max_nodes, or call with interactive_only true)")
        }
        return lines.joined(separator: "\n")
    }

    public func header(shown: Int) -> String {
        "UI \(platform.rawValue) \(device) snapshot \(version): \(elements.count) elements" + (shown < elements.count ? ", showing \(shown)" : "")
            + ". Refs are valid for this snapshot only."
    }

    public static func line(_ e: UIElement) -> String {
        func q(_ s: String) -> String { s.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ") }
        var s = "- \(e.role)"
        if !e.label.isEmpty { s += " \"\(q(String(e.label.prefix(80))))\"" }
        if !e.identifier.isEmpty { s += " [id=\(shortID(e.identifier))]" }
        if !e.value.isEmpty && e.value != e.label { s += " [value=\"\(q(String(e.value.prefix(60))))\"]" }
        s += " [ref=\(e.ref)]"
        if !e.enabled { s += " (disabled)" }
        s += " (\(Int(e.frame.x)),\(Int(e.frame.y)),\(Int(e.frame.width)),\(Int(e.frame.height)))"
        return s
    }

    static func shortID(_ id: String) -> String {
        if let i = id.lastIndex(of: "/") { return String(id[id.index(after: i)...]) }
        return id
    }
}

public enum UITreeBuilder {
    /// Exact roles (lower case, "AX" prefix removed). Substring matching marked containers such as
    /// Table, TabBar, Keyboard and RadioGroup as interactive.
    static let iosInteractive: Set<String> = [
        "button", "textfield", "securetextfield", "searchfield", "switch", "toggle", "link", "cell", "slider", "stepper",
        "picker", "pickerwheel", "datepicker", "segmentedcontrol", "segment", "tab", "tabbarbutton", "checkbox", "radiobutton",
        "menuitem", "menubutton", "popupbutton", "disclosuretriangle", "textview", "key", "incrementarrow", "decrementarrow",
    ]
    static let androidInteractiveSuffix = ["Button", "EditText", "CheckBox", "Switch", "RadioButton", "Spinner", "ToggleButton",
                                           "ImageButton", "SeekBar", "Tab"]

    public static func build(ios nodes: [UINode], device: String, interactiveOnly: Bool) -> UISnapshot {
        var raw: [UIElement] = []
        for root in nodes {
            for n in root.flattened {
                let role = stripAX(n.type ?? "Element")
                let lower = role.lowercased()
                let interactive = iosInteractive.contains(lower)
                raw.append(UIElement(ref: "", role: role, label: n.label ?? "", identifier: n.identifier ?? "", value: n.value ?? "",
                                     frame: n.frame ?? UIFrame(x: 0, y: 0, width: 0, height: 0), enabled: n.enabled ?? true,
                                     interactive: interactive, secure: n.secure ?? false))
            }
        }
        return finish(raw, platform: .ios, device: device, interactiveOnly: interactiveOnly)
    }

    public static func build(android nodes: [AndroidNode], device: String, interactiveOnly: Bool) -> UISnapshot {
        var raw: [UIElement] = []
        for root in nodes {
            for n in root.flattened {
                let role = n.className.split(separator: ".").last.map(String.init) ?? (n.className.isEmpty ? "View" : n.className)
                let interactive = n.clickable || androidInteractiveSuffix.contains { role.hasSuffix($0) }
                let label = !n.text.isEmpty ? n.text : n.contentDescription
                raw.append(UIElement(ref: "", role: role, label: label, identifier: n.resourceID, value: "",
                                     frame: n.bounds ?? UIFrame(x: 0, y: 0, width: 0, height: 0), enabled: n.enabled,
                                     interactive: interactive, secure: n.password ?? false))
            }
        }
        return finish(raw, platform: .android, device: device, interactiveOnly: interactiveOnly)
    }

    static func stripAX(_ s: String) -> String { s.hasPrefix("AX") && s.count > 2 ? String(s.dropFirst(2)) : s }

    /// Filters noise, assigns refs in document order and stamps the version.
    static func finish(_ raw: [UIElement], platform: DevicePlatform, device: String, interactiveOnly: Bool) -> UISnapshot {
        var kept: [UIElement] = []
        for var e in raw {
            let named = !e.label.isEmpty || !e.identifier.isEmpty || !e.value.isEmpty
            if interactiveOnly { guard e.interactive else { continue } }
            else { guard named || e.interactive else { continue } }
            if !e.isVisible && !e.interactive && !named { continue }
            e.ref = "e\(kept.count + 1)"
            kept.append(e)
        }
        return UISnapshot(platform: platform, device: device, version: versionStamp(kept), elements: kept, interactiveOnly: interactiveOnly)
    }

    /// FNV-1a over role, label, id and frame. Refs are excluded so the hash only moves when the screen does.
    static func versionStamp(_ elements: [UIElement]) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        func mix(_ s: String) { for b in s.utf8 { h ^= UInt64(b); h &*= 0x100000001b3 } }
        for e in elements { mix("\(e.role)|\(e.label)|\(e.identifier)|\(e.value)|\(Int(e.frame.x)),\(Int(e.frame.y)),\(Int(e.frame.width)),\(Int(e.frame.height))\n") }
        return "v" + String(h, radix: 16).prefix(8)
    }
}
