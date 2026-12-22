import Foundation

/// One thing an agent did on a device, as a recording sees it.
public enum FlowStep: Sendable, Equatable {
    case tap(UIElement?, x: Double, y: Double, hold: Double?)
    /// `field` is the element the call named; nil when it typed into whatever had the focus.
    case type(String, field: UIElement?, pressReturn: Bool)
    case swipe(direction: String)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double)
    case key(String)
    case open(String)
    case launch(String, arguments: Bool)
    case stop(String)
    case wait(UIQuery, found: UIElement?, gone: Bool, timeout: Double)
    case check(UIQuery, found: UIElement?, visible: Bool)
    /// Something a flow can't replay; named in the notes.
    case other(String)
}

/// Turns the actions an agent took into a Maestro flow. Elements are named by id, then by label; a point is
/// the last resort. Text typed into a password field, or into a field that can't be told apart from one, is
/// never kept: the flow gets a variable instead.
public struct FlowRecorder: Sendable {
    public let platform: DevicePlatform
    public private(set) var steps = 0
    public private(set) var appID: String?
    private var commands: [(launch: String?, lines: [String])] = []
    private var focused: UIElement?
    /// Kept only while recording, to leave out a label that repeats one.
    private var secrets: [String] = []
    public private(set) var variables: [String] = []
    private var points = 0
    private var skipped: [String] = []
    private var launchArguments = false

    /// False where password fields can't be told apart (apksim's view dump doesn't mark them): no typed text
    /// is kept then.
    private let marksSecureFields: Bool

    public init(platform: DevicePlatform, marksSecureFields: Bool = true) {
        self.platform = platform; self.marksSecureFields = marksSecureFields
    }

    /// `screen` is what was on screen when the action was taken.
    public mutating func record(_ step: FlowStep, screen: UISnapshot?) {
        var field: UIElement?
        defer { focused = field }
        switch step {
        case .tap(let e, let x, let y, let hold):
            let target = e ?? screen.flatMap { Self.element(at: x, y, in: $0) }
            field = target.flatMap { Self.isTextField($0) ? $0 : nil }
            let s = target.flatMap { selector($0, screen) } ?? { points += 1; return ["point: '\(Int(x.rounded())),\(Int(y.rounded()))'"] }()
            add([hold == nil ? "- tapOn:" : "- longPressOn:"] + s.map { "    " + $0 })
        case .type(let text, let named, let pressReturn):
            // A remembered focus counts only while the screen can be read: the app may have moved it since.
            let known = named ?? (screen == nil ? nil : focused)
            let secret = !marksSecureFields || known.map { Self.isSecret($0) || !usable($0.label) || !usable($0.value) }
                ?? (screen.map { $0.elements.contains(where: Self.isSecret) } ?? true)
            if secret {
                if !text.isEmpty { add(["- inputText: ${\(variable(for: text))}"]) }
            } else if !text.isEmpty { add(["- inputText: " + Self.quoted(Self.literal(text))]) }
            // The focus is unknown from here: Return and code fields move on to the next field by themselves.
            if pressReturn { add(["- pressKey: Enter"]) }
        case .swipe(let d): add(["- swipe:", "    direction: \(d.uppercased())"])
        case .drag(let ax, let ay, let bx, let by):
            points += 1
            add(["- swipe:", "    start: '\(Int(ax)),\(Int(ay))'", "    end: '\(Int(bx)),\(Int(by))'"])
        case .key(let raw):
            let k = raw.lowercased().replacingOccurrences(of: "keycode_", with: "")
            if k == "back" { add(["- back"]) }
            else if let name = Self.keys[k] { add(["- pressKey: \(name)"]) }
            else { skipped.append("key \(raw)") }
        case .open(let url):
            if Self.looksSecret(url) { add(["- openLink: ${\(variable(for: url, name: "LINK"))}"]) }
            else { add(["- openLink: " + Self.quoted(Self.literal(url))]) }
        case .launch(let app, let arguments):
            if appID == nil { appID = app }
            launchArguments = launchArguments || arguments
            commands.append((app, [])); steps += 1
        case .stop(let app): add(["- stopApp:", "    appId: \(Self.quoted(app))"])
        case .wait(let q, let found, let gone, let timeout):
            field = focused
            guard usable(q.label ?? "") else { skipped.append("a wait for text that was not saved"); return }
            add(["- extendedWaitUntil:", gone ? "    notVisible:" : "    visible:"] + condition(q, found, screen).map { "      " + $0 }
                + ["    timeout: \(Int(timeout * 1000))"])
        case .check(let q, let found, let visible):
            field = focused
            guard usable(q.label ?? "") else { skipped.append("a check for text that was not saved"); return }
            add([visible ? "- assertVisible:" : "- assertNotVisible:"] + condition(q, found, screen).map { "    " + $0 })
        case .other(let what): skipped.append(what)
        }
    }

    private mutating func add(_ lines: [String]) { commands.append((nil, lines)); steps += 1 }

    /// The flow file, and what to know about it. Nil without an app id or without steps.
    public func flow(appID given: String?) -> (yaml: String, notes: [String])? {
        guard let app = given ?? appID, !commands.isEmpty else { return nil }
        var notes: [String] = []
        var lines = ["appId: \(app)", "---"]
        if commands.first?.launch == nil {
            lines.append("- launchApp")
            notes.append("The recording didn't start with a launch, so the flow launches the app first. Check that it then opens on the same screen.")
        }
        var hidden = 0
        for c in commands {
            if c.lines.contains(where: showsSecret) { hidden += 1; continue }
            if let l = c.launch { lines += l == app ? ["- launchApp"] : ["- launchApp:", "    appId: \(Self.quoted(l))"] } else { lines += c.lines }
        }
        if !variables.isEmpty {
            notes.append("Text for \(variables.joined(separator: ", ")) was not saved (a password field, or it could have been one). Pass it to flow_run in env, such as \(variables[0])=value.")
        }
        if hidden > 0 { notes.append("\(hidden) step(s) were left out because they contained that text.") }
        if points > 0 { notes.append("\(points) step(s) use coordinates because nothing there has a usable id or label; those fit this screen size only. An accessibility id in the app fixes that.") }
        if launchArguments { notes.append("Launch arguments were left out.") }
        if !skipped.isEmpty { notes.append("Not recorded: " + Set(skipped).sorted().joined(separator: ", ") + ".") }
        return (lines.joined(separator: "\n") + "\n", notes)
    }

    // MARK: Selectors

    /// Maestro's lines for one element: id, else label, with an index when several match. Nil when it has neither.
    func selector(_ e: UIElement, _ screen: UISnapshot?) -> [String]? {
        let all = screen?.elements ?? [e]
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        let id = UISnapshot.shortID(e.identifier)
        let label = usable(e.label) ? e.label : ""
        let byID = id.isEmpty ? [] : all.filter { same(UISnapshot.shortID($0.identifier), id) }
        let byLabel = label.isEmpty ? [] : all.filter { same($0.label, label) || same($0.value, label) }
        let idLine = "id: " + Self.quoted(Self.pattern(id)), textLine = "text: " + Self.quoted(Self.pattern(label))
        if !id.isEmpty && byID.count <= 1 { return [idLine] }
        if !label.isEmpty && byLabel.count <= 1 { return [textLine] }
        if !id.isEmpty, !label.isEmpty, byID.filter({ same($0.label, label) }).count <= 1 { return [idLine, textLine] }
        let group = id.isEmpty ? byLabel : byID
        if group.isEmpty {
            // A row without a name of its own: something named inside it will do.
            return all.first { x in
                x != e && usable(x.label) && !x.label.isEmpty && x.isVisible && Self.contains(e.frame, x.frame)
                    && all.filter { same($0.label, x.label) }.count == 1
            }.map { ["text: " + Self.quoted(Self.pattern($0.label))] }
        }
        // Maestro counts matches from the top, then from the left.
        let sorted = group.sorted { ($0.frame.y, $0.frame.x) < ($1.frame.y, $1.frame.x) }
        guard let i = sorted.firstIndex(where: { $0.frame == e.frame }) else { return nil }
        return [id.isEmpty ? textLine : idLine, "index: \(i)"]
    }

    private func condition(_ q: UIQuery, _ found: UIElement?, _ screen: UISnapshot?) -> [String] {
        if let id = q.id, !id.isEmpty { return ["id: " + Self.quoted(Self.pattern(id))] }
        if let found, !found.label.isEmpty, usable(found.label) { return ["text: " + Self.quoted(Self.pattern(found.label))] }
        return ["text: " + Self.quoted(".*" + Self.pattern(q.label ?? "") + ".*")]
    }

    /// The last check before writing: a step recorded before its text turned out to be private. Ids come from
    /// the app's code, so a password that happens to be part of one doesn't count.
    private func showsSecret(_ line: String) -> Bool {
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("id:") || l.hasPrefix("- inputText: ${") || l.hasPrefix("- openLink: ${") { return false }
        return secrets.contains { s in
            s.count >= 4 && [s, Self.pattern(s), Self.literal(s)].contains { v in
                l.contains(v) || l.contains(Self.quoted(v).dropFirst().dropLast())
            }
        }
    }

    private func usable(_ label: String) -> Bool {
        label.count <= 120 && !secrets.contains { !$0.isEmpty && label.contains($0) }
    }

    /// The smallest control under a point, for a tap given as coordinates.
    static func element(at x: Double, _ y: Double, in s: UISnapshot) -> UIElement? {
        s.elements.filter { e in
            e.interactive && e.isVisible && x >= e.frame.x && y >= e.frame.y && x <= e.frame.x + e.frame.width && y <= e.frame.y + e.frame.height
        }.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    static func contains(_ a: UIFrame, _ b: UIFrame) -> Bool {
        b.x >= a.x && b.y >= a.y && b.x + b.width <= a.x + a.width && b.y + b.height <= a.y + a.height
    }

    // MARK: Secrets

    static func isTextField(_ e: UIElement) -> Bool {
        let r = e.role.lowercased()
        return e.secure || ["textfield", "edittext", "searchfield", "autocomplete"].contains { r.contains($0) }
    }

    /// A password field, or one whose name says it takes something private.
    static func isSecret(_ e: UIElement) -> Bool {
        if e.secure || e.role.lowercased().contains("secure") { return true }
        guard isTextField(e) else { return false }
        if let c = e.value.first ?? e.label.first, "•●*".contains(c) { return true }
        return looksSecret(e.label + " " + e.identifier)
    }

    static func looksSecret(_ s: String) -> Bool {
        s.range(of: #"passw|passcode|pass_?phrase|secret|token|api_?-?key|\bpin\b|_pin\b|\botp\b|one.?time|verification|\bcvv|\bcvc|card.?number|\bssn\b|[?&](code|key|auth)="#,
                options: [.regularExpression, .caseInsensitive]) != nil
    }

    private mutating func variable(for text: String, name: String = "PASSWORD") -> String {
        if let i = secrets.firstIndex(of: text) { return variables[i] }
        var v = name, n = 2
        while variables.contains(v) { v = "\(name)_\(n)"; n += 1 }
        secrets.append(text); variables.append(v)
        return v
    }

    // MARK: Text

    static let keys = ["home": "Home", "lock": "Lock", "power": "Power", "enter": "Enter", "tab": "Tab", "del": "Backspace", "delete": "Backspace",
                       "volume_up": "Volume Up", "volume_down": "Volume Down"]

    /// Maestro reads ids and labels as regular expressions.
    static func pattern(_ s: String) -> String {
        var out = ""
        for c in s {
            if c.isNewline { out += "\\s"; continue }
            if "\\^$.|?*+()[]{}".contains(c) { out += "\\" }
            out.append(c)
        }
        return out
    }
    /// `${...}` in typed text is a JavaScript expression to Maestro.
    static func literal(_ s: String) -> String { s.replacingOccurrences(of: "${", with: "\\${") }

    /// A YAML string on one line: single quotes take everything as is, except line breaks.
    static func quoted(_ s: String) -> String {
        guard s.contains(where: { $0.isNewline || $0 == "\t" }) else { return "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
        var out = ""
        for c in s {
            switch c {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\t": out += "\\t"
            case _ where c.isNewline: out += "\\n"
            default: out.append(c)
            }
        }
        return "\"" + out + "\""
    }
}
