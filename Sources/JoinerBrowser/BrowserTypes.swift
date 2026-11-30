import Foundation

public struct BrowserError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public enum BrowserBlock: Sendable, Equatable {
    case text(String)
    case image(Data, mimeType: String)
}

public struct BrowserToolResult: Sendable {
    public var ok: Bool
    public var blocks: [BrowserBlock]
    /// Machine-readable copy of the result as a JSON object string, for tools with an output schema
    /// (`browser_tabs`). The daemon's router passes it on as `structuredContent`.
    public var structuredJSON: String? = nil
    public init(ok: Bool, blocks: [BrowserBlock], structuredJSON: String? = nil) {
        self.ok = ok; self.blocks = blocks; self.structuredJSON = structuredJSON
    }
    public static func text(_ s: String) -> BrowserToolResult { BrowserToolResult(ok: true, blocks: [.text(s)]) }
    public static func fail(_ s: String) -> BrowserToolResult { BrowserToolResult(ok: false, blocks: [.text(s)]) }
}

public struct ConsoleEntry: Sendable, Equatable {
    public var seq: Int
    public var level: String      // log, info, warn, error
    public var text: String
    public var location: String?

    static let rank: [String: Int] = ["log": 0, "info": 1, "warn": 2, "error": 3]
    public var line: String { "[\(level)] \(text)" + (location.map { " (\($0))" } ?? "") }
}

public struct NetworkEntry: Sendable, Equatable {
    public var id: String
    public var method: String
    public var url: String
    public var type: String
    public var status: Int?
    public var mime: String?
    public var startedAt: Double
    public var durationMS: Double?
    public var bytes: Int?
    public var error: String?

    public var failed: Bool { error != nil || (status ?? 0) >= 400 }
    public var line: String {
        var parts = [method, status.map(String.init) ?? (error == nil ? "pending" : "failed"), type.lowercased()]
        if let d = durationMS { parts.append("\(Int(d)) ms") }
        if let b = bytes, b > 0 { parts.append(b > 2048 ? "\(b / 1024) KB" : "\(b) B") }
        return parts.joined(separator: " ") + " " + (url.count > 160 ? String(url.prefix(160)) + "…" : url) + (error.map { " [\($0)]" } ?? "")
    }
}

public struct ElementTarget: Sendable {
    public var ref: String?
    public var selector: String?
    public var text: String?
    public var label: String?
    public init(ref: String? = nil, selector: String? = nil, text: String? = nil, label: String? = nil) {
        self.ref = ref; self.selector = selector; self.text = text; self.label = label
    }
    public var isEmpty: Bool { [ref, selector, text, label].allSatisfy { ($0 ?? "").isEmpty } }
}

/// Fixed-size ring: keeps the newest `limit` items.
struct Ring<T> {
    private(set) var items: [T] = []
    let limit: Int
    init(limit: Int) { self.limit = limit }
    mutating func append(_ x: T) { items.append(x); if items.count > limit { items.removeFirst(items.count - limit) } }
    mutating func removeAll() { items.removeAll() }
}

enum FNV {
    static func hash(_ data: Data) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in data { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return h
    }
}

enum JS {
    /// A JSON string literal safe to embed in JavaScript source.
    static func literal(_ s: String) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed]),
              var t = String(data: d, encoding: .utf8) else { return "\"\"" }
        t.removeFirst(); t.removeLast()
        return t.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// Finds visible elements by text or label and stashes them on window.__jcCand. Returns {count, descs}.
    static func finder(query: String, label: Bool) -> String {
        """
        (() => {
          const norm = s => (s || '').replace(/\\s+/g, ' ').trim().toLowerCase();
          const q = norm(\(literal(query)));
          const isLabel = \(label ? "true" : "false");
          const visible = e => { const r = e.getBoundingClientRect(); const cs = getComputedStyle(e);
            return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none'; };
          const interactiveSel = 'a,button,input,select,textarea,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=switch],[role=option],[onclick]';
          const textOf = e => {
            if (e.tagName === 'INPUT' && ['submit','button','reset'].includes(e.type)) return norm(e.value);
            if (e.tagName === 'INPUT' || e.tagName === 'TEXTAREA') return norm(e.placeholder || '');
            return norm(e.innerText || e.textContent);
          };
          const names = e => [textOf(e), norm(e.getAttribute('aria-label')), norm(e.getAttribute('title')), norm(e.getAttribute('placeholder')), norm(e.getAttribute('name'))];
          let found = [];
          if (isLabel) {
            for (const l of document.querySelectorAll('label')) {
              if (norm(l.innerText).includes(q) && l.control) found.push(l.control);
            }
            for (const e of document.querySelectorAll('input,textarea,select,[contenteditable=true],[role=textbox],[role=combobox]')) {
              if (names(e).some(n => n && n.includes(q))) found.push(e);
            }
          } else {
            const all = Array.from(document.querySelectorAll('body *')).filter(visible);
            let exact = all.filter(e => names(e).some(n => n === q));
            if (!exact.length) exact = all.filter(e => e.matches(interactiveSel) && names(e).some(n => n && n.includes(q)));
            if (!exact.length) exact = all.filter(e => textOf(e).includes(q) && !Array.from(e.children).some(c => textOf(c).includes(q)));
            found = exact.map(e => e.closest(interactiveSel) || e);
          }
          found = Array.from(new Set(found)).filter(visible);
          found = found.filter(e => !found.some(o => o !== e && e.contains(o) && o.matches(interactiveSel)));
          window.__jcCand = found;
          const desc = e => e.tagName.toLowerCase() + (e.id ? '#' + e.id : '') + ' "' + (textOf(e) || norm(e.getAttribute('aria-label')) ).slice(0, 50) + '"';
          return { count: found.length, descs: found.slice(0, 8).map(desc) };
        })()
        """
    }

    static let selectOption = """
    function(value, label) {
      if (this.tagName !== 'SELECT') return { error: 'Element is a ' + this.tagName.toLowerCase() + ', not a select.' };
      const opts = Array.from(this.options);
      let i = opts.findIndex(o => value != null && o.value === value);
      if (i < 0) i = opts.findIndex(o => (label != null ? label : value) != null && o.text.trim() === (label != null ? label : value));
      if (i < 0) return { error: 'No option matches. Options: ' + opts.slice(0, 15).map(o => o.text.trim() + ' (' + o.value + ')').join(', ') };
      this.selectedIndex = i;
      this.dispatchEvent(new Event('input', { bubbles: true }));
      this.dispatchEvent(new Event('change', { bubbles: true }));
      return { selected: opts[i].text.trim() };
    }
    """

    static let selectAllText = """
    function() {
      if (this.select && this.tagName !== 'SELECT') { this.select(); return this.tagName; }
      const r = document.createRange(); r.selectNodeContents(this);
      const s = getSelection(); s.removeAllRanges(); s.addRange(r);
      return this.tagName;
    }
    """

    static let coveredBy = """
    function(x, y) {
      const e = document.elementFromPoint(x, y);
      if (!e) return 'nothing';
      if (this === e || this.contains(e) || e.contains(this)) return '';
      return e.tagName.toLowerCase() + (e.id ? '#' + e.id : '');
    }
    """
}
