import CoreGraphics
import Foundation

/// One accessibility element as the agent sees it. Built from AX attributes by `CUAccessibility`; kept a
/// plain value so the serializer is testable without a live app.
public struct CUNode: Sendable, Hashable {
    /// Stable for the element's lifetime within one app (`a12`), the handle `cu_click` and friends take.
    public var ref: String
    /// AX role (`AXButton`).
    public var role: String
    public var subrole: String?
    /// Title, description or label, whichever the element has.
    public var label: String?
    public var value: String?
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    /// Frame relative to the window's top-left corner, in points.
    public var frame: CGRect?
    /// AX actions it supports (`AXPress`, `AXShowMenu`, ...).
    public var actions: [String]
    public var children: [CUNode]

    public init(ref: String, role: String, subrole: String? = nil, label: String? = nil, value: String? = nil,
                enabled: Bool = true, focused: Bool = false, selected: Bool = false, frame: CGRect? = nil,
                actions: [String] = [], children: [CUNode] = []) {
        self.ref = ref; self.role = role; self.subrole = subrole; self.label = label; self.value = value
        self.enabled = enabled; self.focused = focused; self.selected = selected; self.frame = frame
        self.actions = actions; self.children = children
    }
}

/// Compact text form of an AX tree, in the spirit of `browser_snapshot`: one line per element, indented by
/// depth, with its ref, role, label, value, state and frame. Unlabeled single-child containers are folded
/// away and empty leaves dropped, which keeps a typical window to a few hundred lines.
public enum CUTreeText {
    public static let maxText = 80

    /// Short role names agents read easily.
    static let roleNames: [String: String] = [
        "AXStaticText": "text", "AXTextField": "textfield", "AXTextArea": "textarea", "AXButton": "button",
        "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXPopUpButton": "popup", "AXMenuButton": "menubutton",
        "AXComboBox": "combobox", "AXSlider": "slider", "AXIncrementor": "stepper", "AXLink": "link",
        "AXImage": "image", "AXWindow": "window", "AXSheet": "sheet", "AXDialog": "dialog", "AXToolbar": "toolbar",
        "AXTabGroup": "tabs", "AXTable": "table", "AXOutline": "outline", "AXRow": "row", "AXCell": "cell",
        "AXColumn": "column", "AXList": "list", "AXScrollArea": "scrollarea", "AXGroup": "group",
        "AXSplitGroup": "split", "AXMenuBar": "menubar", "AXMenuBarItem": "menubaritem", "AXMenu": "menu",
        "AXMenuItem": "menuitem", "AXWebArea": "webarea", "AXHeading": "heading", "AXSearchField": "searchfield",
        "AXDisclosureTriangle": "disclosure", "AXProgressIndicator": "progress", "AXValueIndicator": "indicator",
        "AXScrollBar": "scrollbar", "AXSplitter": "splitter", "AXColorWell": "colorwell", "AXSegmentedControl": "segmented",
    ]

    /// Containers that add nothing when they have no label and one child.
    static let foldable: Set<String> = ["AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea", "AXLayoutItem", "AXUnknown"]

    public static func roleName(_ role: String) -> String {
        if let n = roleNames[role] { return n }
        let bare = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        return bare.prefix(1).lowercased() + bare.dropFirst()
    }

    /// The tree as text. `maxLines` caps the output; the rest is counted in a final line.
    public static func render(_ root: CUNode, maxLines: Int = 600) -> String {
        var lines: [String] = []
        var omitted = 0
        func visit(_ n: CUNode, _ depth: Int) {
            if isFoldable(n) {
                for c in n.children { visit(c, depth) }
                return
            }
            if isEmptyLeaf(n) { return }
            if lines.count >= maxLines { omitted += 1 + count(n.children); return }
            lines.append(String(repeating: "  ", count: depth) + line(n))
            for c in n.children { visit(c, depth + 1) }
        }
        visit(root, 0)
        if omitted > 0 { lines.append("(\(omitted) more elements not shown: snapshot a ref to see its subtree)") }
        return lines.joined(separator: "\n")
    }

    static func count(_ nodes: [CUNode]) -> Int { nodes.reduce(0) { $0 + 1 + count($1.children) } }

    static func isFoldable(_ n: CUNode) -> Bool {
        foldable.contains(n.role) && n.label == nil && n.value == nil && n.children.count == 1 && !n.focused
    }

    static func isEmptyLeaf(_ n: CUNode) -> Bool {
        n.children.isEmpty && n.label == nil && n.value == nil && !n.focused
            && (n.actions.isEmpty || foldable.contains(n.role))
    }

    /// `- button "Save" [a12] @12,40 80x24 disabled`
    public static func line(_ n: CUNode) -> String {
        var s = "- " + roleName(n.role)
        if let sub = n.subrole, sub != n.role, let short = subroleNote(sub) { s += "(\(short))" }
        if let l = n.label { s += " \"\(clip(l))\"" }
        s += " [\(n.ref)]"
        if let v = n.value, v != n.label { s += " = \"\(clip(v))\"" }
        if let f = n.frame { s += " @\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))" }
        var flags: [String] = []
        if !n.enabled { flags.append("disabled") }
        if n.focused { flags.append("focused") }
        if n.selected { flags.append("selected") }
        let extra = n.actions.filter { $0 != "AXPress" && $0 != "AXScrollToVisible" && $0 != "AXShowDefaultUI" && $0 != "AXShowAlternateUI" }
            .map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 }
        if !extra.isEmpty { flags.append("actions:" + extra.joined(separator: ",")) }
        if !flags.isEmpty { s += " " + flags.joined(separator: " ") }
        return s
    }

    static func subroleNote(_ sub: String) -> String? {
        switch sub {
        case "AXSecureTextField": return "secure"
        case "AXCloseButton": return "close"
        case "AXMinimizeButton": return "minimize"
        case "AXZoomButton", "AXFullScreenButton": return "zoom"
        case "AXSearchField": return "search"
        case "AXSwitch", "AXToggle": return "switch"
        default: return nil
        }
    }

    /// One line, at most `maxText` characters.
    public static func clip(_ s: String) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'")
        return flat.count > maxText ? String(flat.prefix(maxText - 1)) + "…" : flat
    }
}
