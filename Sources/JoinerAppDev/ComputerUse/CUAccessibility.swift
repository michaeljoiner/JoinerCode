import JoinerProtocol
import ApplicationServices
import CoreGraphics
import Foundation

/// An AXUIElement usable as a dictionary key: CFEqual and CFHash say whether two handles name the same
/// element, which is what keeps refs stable across snapshots.
struct CUElementKey: Hashable {
    let element: AXUIElement
    static func == (a: CUElementKey, b: CUElementKey) -> Bool { CFEqual(a.element, b.element) }
    func hash(into h: inout Hasher) { h.combine(CFHash(element)) }
}

/// Refs for one app's elements. The same element keeps its ref for as long as the registry lives (until the
/// app quits or it grows past `limit`, when it starts over and says so).
final class CURefRegistry {
    private var byKey: [CUElementKey: String] = [:]
    private var byRef: [String: AXUIElement] = [:]
    private var next = 1
    private let limit: Int
    private(set) var generation = 0

    init(limit: Int = 20_000) { self.limit = limit }

    func ref(for e: AXUIElement) -> String {
        let k = CUElementKey(element: e)
        if let r = byKey[k] { return r }
        if byKey.count >= limit { byKey = [:]; byRef = [:]; generation += 1 }
        let r = "a\(next)"
        next += 1
        byKey[k] = r; byRef[r] = e
        return r
    }

    func element(_ ref: String) -> AXUIElement? { byRef[ref] }
}

/// Reads and acts on another app through the Accessibility API. Every call is IPC to the target app,
/// bounded by a short messaging timeout so a hung app can't stall the daemon. Not thread safe: `CUEngine`
/// calls it from its own serial queue.
enum CUAX {
    static let messagingTimeout: Float = 1.5

    static func app(_ pid: pid_t) -> AXUIElement {
        let e = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(e, messagingTimeout)
        return e
    }

    static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }

    static func string(_ e: AXUIElement, _ name: String) -> String? {
        guard let v = attr(e, name) else { return nil }
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let n = v as? NSNumber { return n.stringValue }
        if let u = v as? URL { return u.absoluteString }
        return nil
    }

    static func bool(_ e: AXUIElement, _ name: String) -> Bool? { (attr(e, name) as? NSNumber)?.boolValue }

    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)   // type checked on the line above
    }

    static func elements(_ e: AXUIElement, _ name: String) -> [AXUIElement] {
        guard let arr = attr(e, name) as? [AnyObject] else { return [] }
        return arr.compactMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    static func children(_ e: AXUIElement) -> [AXUIElement] { elements(e, kAXChildrenAttribute) }

    /// Global screen frame in points (top-left origin).
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = attr(e, kAXPositionAttribute), let s = attr(e, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(e, &names) == .success, let list = names as? [String] else { return [] }
        return list
    }

    static func isSettable(_ e: AXUIElement, _ name: String) -> Bool {
        var ok: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(e, name as CFString, &ok) == .success && ok.boolValue
    }

    static func role(_ e: AXUIElement) -> String { string(e, kAXRoleAttribute) ?? "AXUnknown" }

    static func pid(_ e: AXUIElement) -> pid_t? {
        var p: pid_t = 0
        return AXUIElementGetPid(e, &p) == .success ? p : nil
    }

    /// Title, description, label or placeholder, whichever comes first.
    static func label(_ e: AXUIElement) -> String? {
        string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute)
            ?? string(e, "AXLabel") ?? string(e, kAXHelpAttribute) ?? string(e, kAXPlaceholderValueAttribute)
    }

    /// The value as text. Secure fields never give theirs.
    static func value(_ e: AXUIElement, role: String, subrole: String?) -> String? {
        if subrole == kAXSecureTextFieldSubrole { return nil }
        if role == kAXStaticTextRole as String { return string(e, kAXValueAttribute) }
        guard let v = attr(e, kAXValueAttribute) else { return nil }
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    // MARK: Snapshot

    struct WalkLimits {
        var maxDepth = 40
        var maxNodes = 2_500
    }

    /// Builds the node tree under `root`. Frames are relative to `origin` (the window's top-left).
    static func snapshot(_ root: AXUIElement, origin: CGPoint, refs: CURefRegistry, limits: WalkLimits = WalkLimits()) -> CUNode {
        var budget = limits.maxNodes
        func node(_ e: AXUIElement, depth: Int) -> CUNode {
            budget -= 1
            let role = role(e)
            let sub = string(e, kAXSubroleAttribute)
            var label = label(e)
            let value = value(e, role: role, subrole: sub)
            // Static text carries its words in the value; show them as the label.
            if role == kAXStaticTextRole as String, label == nil { label = value }
            let f = frame(e).map { CGRect(x: $0.minX - origin.x, y: $0.minY - origin.y, width: $0.width, height: $0.height) }
            var kids: [CUNode] = []
            if depth < limits.maxDepth {
                for c in children(e) where budget > 0 { kids.append(node(c, depth: depth + 1)) }
            }
            return CUNode(ref: refs.ref(for: e), role: role, subrole: sub, label: label,
                          value: role == kAXStaticTextRole as String ? nil : value,
                          enabled: bool(e, kAXEnabledAttribute) ?? true, focused: bool(e, kAXFocusedAttribute) ?? false,
                          selected: bool(e, kAXSelectedAttribute) ?? false, frame: f, actions: actions(e), children: kids)
        }
        return node(root, depth: 0)
    }

    /// The first element under `root` (breadth first, bounded) that `match` accepts.
    static func find(in root: AXUIElement, maxNodes: Int = 4_000, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [root], seen = 0
        while !queue.isEmpty, seen < maxNodes {
            let e = queue.removeFirst()
            seen += 1
            if match(e) { return e }
            queue += children(e)
        }
        return nil
    }

    /// Whether `text` shows anywhere under `root` (label or value, case-insensitive).
    static func containsText(_ text: String, in root: AXUIElement) -> Bool {
        find(in: root) { e in
            let r = role(e), sub = string(e, kAXSubroleAttribute)
            return [label(e), value(e, role: r, subrole: sub)].contains { $0?.localizedCaseInsensitiveContains(text) == true }
        } != nil
    }

    // MARK: Actions

    static func perform(_ e: AXUIElement, _ action: String) -> AXError {
        AXUIElementPerformAction(e, action as CFString)
    }

    static func set(_ e: AXUIElement, _ name: String, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(e, name as CFString, value)
    }

    /// The menu item at `path` (titles, case-insensitive, trailing dots ignored) in the app's menu bar.
    /// Closed menus still list their items, so the item can be pressed without opening anything.
    static func menuItem(app: AXUIElement, path: [String]) -> (item: AXUIElement?, missing: String?, available: [String]) {
        guard var current = element(app, kAXMenuBarAttribute) else { return (nil, path.first, []) }
        for (i, step) in path.enumerated() {
            var items = children(current)
            // A menu bar item or a submenu item holds its entries in one AXMenu child.
            if items.count == 1, role(items[0]) == kAXMenuRole as String { items = children(items[0]) }
            let titles = items.compactMap { string($0, kAXTitleAttribute) }
            guard let next = items.first(where: { menuTitle(string($0, kAXTitleAttribute)) == menuTitle(step) }) else {
                return (nil, step, titles)
            }
            if i == path.count - 1 { return (next, nil, titles) }
            current = next
        }
        return (nil, path.last, [])
    }

    static func menuTitle(_ s: String?) -> String {
        var t = (s ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        while t.hasSuffix("…") || t.hasSuffix(".") { t.removeLast() }
        return t
    }

    /// Human text for an AX failure.
    static func describe(_ err: AXError) -> String {
        switch err {
        case .success: return "ok"
        case .apiDisabled: return "\(DaemonAccess.Panes.control) access is off for JoinerCode Agents (joinerd)"
        case .actionUnsupported: return "the element doesn't support that action"
        case .attributeUnsupported: return "the element doesn't have that attribute"
        case .cannotComplete: return "the app didn't answer in time"
        case .invalidUIElement: return "the element is gone (take a new snapshot)"
        case .illegalArgument: return "the app rejected the value"
        case .notImplemented: return "the app doesn't implement that"
        default: return "AX error \(err.rawValue)"
        }
    }
}
