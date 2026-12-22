import Foundation

// How Showcase pages look when the agent brings no design of its own: one stylesheet, light and dark, for
// Markdown, screenshot sets and plain HTML, so a plan from any agent reads the same on every device.

enum PageTemplate {
    /// Pages load nothing from and send nothing to the network: everything they need is in the saved copy.
    /// Scripts run (tabs, charts, sliders) but have nowhere to send what the page says.
    static let policy = "default-src 'none'; img-src data: blob:; media-src data: blob:; font-src data:; style-src 'unsafe-inline' data:; "
        + "script-src 'unsafe-inline' 'unsafe-eval' data: blob:; worker-src blob:; frame-src data: blob:; connect-src data: blob:; form-action 'none'; base-uri 'none'"

    static let css = """
    :root{color-scheme:light dark;--bg:#fff;--card:#f5f5f7;--line:#d9d9de;--text:#1b1b1f;--muted:#5f5f68;--accent:#0a66c8;--ok:#1a7a4c;--warn:#8f5600;--bad:#c22f38}
    @media(prefers-color-scheme:dark){:root{--bg:#0d0d0f;--card:#19191c;--line:#2e2e33;--text:#f2f2f5;--muted:#a1a1aa;--accent:#6db3ff;--ok:#54c98d;--warn:#f0b04a;--bad:#ff7a80}}
    *{box-sizing:border-box}html{-webkit-text-size-adjust:100%}
    body{margin:0 auto;max-width:920px;padding:28px 20px 56px;background:var(--bg);color:var(--text);font:16px/1.55 -apple-system,system-ui,"Segoe UI",Roboto,sans-serif;overflow-wrap:break-word}
    h1,h2,h3,h4{line-height:1.25;text-wrap:balance;margin:1.7em 0 .5em}h1{font-size:1.75em;letter-spacing:-.015em;margin-top:0}h2{font-size:1.3em}h3{font-size:1.08em}h4{font-size:1em;color:var(--muted)}
    p,ul,ol,table,pre,blockquote,figure,details{margin:0 0 1em}ul,ol{padding-left:1.4em}li{margin:.25em 0}li>p{margin:0}li ul,li ol{margin-bottom:0}
    a{color:var(--accent)}hr{border:0;border-top:1px solid var(--line);margin:2em 0}img,video,svg{max-width:100%;height:auto;border-radius:8px}
    code,pre,kbd{font:.88em/1.5 ui-monospace,"SF Mono",Menlo,monospace}code,kbd{background:var(--card);border-radius:5px;padding:.12em .35em}
    pre{background:var(--card);border-radius:10px;padding:14px 16px;overflow-x:auto}pre code{background:none;padding:0}
    .jc-scroll{overflow-x:auto;margin:0 0 1em}.jc-scroll table{margin:0}table{border-collapse:collapse;width:100%;font-variant-numeric:tabular-nums}
    th,td{text-align:left;vertical-align:top;padding:9px 14px 9px 0;border-bottom:1px solid var(--line)}th{font-weight:600;color:var(--muted);font-size:.9em}
    blockquote{margin-left:0;padding:2px 0 2px 16px;border-left:3px solid var(--line);color:var(--muted)}blockquote>:last-child{margin-bottom:0}
    .jc-task{list-style:none;margin-left:-1.4em;display:flex;gap:9px;align-items:baseline}.jc-task input{accent-color:var(--accent);margin:0;flex:none;transform:translateY(2px)}
    .jc-note{background:var(--card);border-radius:10px;padding:13px 16px;margin:0 0 1em}.jc-note>b:first-child{display:block;margin-bottom:2px}.jc-note>:last-child{margin-bottom:0}
    .jc-note.warning>b:first-child,.jc-note.caution>b:first-child{color:var(--warn)}.jc-note.danger>b:first-child{color:var(--bad)}.jc-note.tip>b:first-child,.jc-note.success>b:first-child{color:var(--ok)}
    .jc-grid{display:grid;gap:14px;grid-template-columns:repeat(auto-fill,minmax(min(100%,230px),1fr));margin:0 0 1em}.jc-card{background:var(--card);border-radius:12px;padding:15px 17px}.jc-card>:last-child{margin-bottom:0}.jc-card>:first-child{margin-top:0}
    .jc-compare{display:grid;gap:14px;grid-template-columns:repeat(auto-fit,minmax(min(100%,280px),1fr));margin:0 0 1em;align-items:start}
    .jc-shots{display:grid;gap:18px;grid-template-columns:repeat(auto-fill,minmax(min(100%,210px),1fr));align-items:start}.jc-shots.wide{grid-template-columns:repeat(auto-fill,minmax(min(100%,380px),1fr))}
    figure{margin:0}figure img{display:block;width:100%;cursor:zoom-in}figcaption{color:var(--muted);font-size:.88em;margin-top:7px}
    dialog{border:0;padding:0;background:none;max-width:none;max-height:none;width:100vw;height:100vh;overflow:auto}dialog::backdrop{background:#000d}dialog img{display:block;margin:auto;max-width:100vw;max-height:100vh;min-height:0;border-radius:0;cursor:zoom-out}dialog[open]{display:grid;place-items:center}
    @media print{body{max-width:none}}
    """

    /// Under every page an agent styles itself: the shared tokens and `jc-` blocks to build with, and
    /// guards that keep a fixed-width layout inside a phone's width. All in `:where()` (no weight), so
    /// any rule of the page wins; it standardizes what the page leaves unsaid. Light unless the page says
    /// it handles dark (`<meta name="color-scheme" content="light dark">`): a page drawn for a light
    /// background must not get dark tokens under it.
    static let base = """
    :root{--bg:#fff;--card:#f5f5f7;--line:#d9d9de;--text:#1b1b1f;--muted:#5f5f68;--accent:#0a66c8;--ok:#1a7a4c;--warn:#8f5600;--bad:#c22f38}
    @media(prefers-color-scheme:dark){:root:has(meta[name=color-scheme][content*=dark]){--bg:#0d0d0f;--card:#19191c;--line:#2e2e33;--text:#f2f2f5;--muted:#a1a1aa;--accent:#6db3ff;--ok:#54c98d;--warn:#f0b04a;--bad:#ff7a80}}
    :where(html){-webkit-text-size-adjust:100%}:where(body){font-family:-apple-system,system-ui,"Segoe UI",Roboto,sans-serif;overflow-wrap:break-word}
    :where(body :not(table)){max-width:100%;box-sizing:border-box}:where(img,video){height:auto}
    :where(pre){overflow-x:auto;max-width:100%}:where(table){max-width:100%}:where(.jc-scroll){overflow-x:auto;max-width:100%}
    :where(.jc-grid){display:grid;gap:14px;grid-template-columns:repeat(auto-fill,minmax(min(100%,230px),1fr));margin:0 0 1em}
    :where(.jc-card){background:var(--card);border-radius:12px;padding:15px 17px}
    :where(.jc-compare){display:grid;gap:14px;grid-template-columns:repeat(auto-fit,minmax(min(100%,280px),1fr));margin:0 0 1em;align-items:start}
    :where(.jc-note){background:var(--card);border-radius:10px;padding:13px 16px;margin:0 0 1em}
    :where(.jc-note.warning,.jc-note.caution)>b:first-child{color:var(--warn)}:where(.jc-note.danger)>b:first-child{color:var(--bad)}:where(.jc-note.tip,.jc-note.success)>b:first-child{color:var(--ok)}
    """

    /// The last guard, for what `base` can't reflow (fixed-width rows, padding past the edge): a table
    /// wider than the screen is wrapped to scroll on its own, and if the page is still wider than the
    /// screen it is scaled down to fit, measured again after each step (never below 40%). Runs after
    /// load, after late fonts and pictures, and on rotation.
    static let fit = """
    (()=>{let busy=0;const fit=()=>{busy=0;const d=document.documentElement,b=document.body;if(!b)return;b.style.zoom='';
    const w=innerWidth;for(const t of b.querySelectorAll('table')){const p=t.parentElement;if(t.scrollWidth>w&&p&&!p.classList.contains('jc-scroll')&&getComputedStyle(p).overflowX==='visible'){const s=document.createElement('div');s.className='jc-scroll';p.insertBefore(s,t);s.appendChild(t)}}
    let z=1;for(let i=0;i<8&&d.scrollWidth>w+1&&z>.4;i++){z=Math.max(.4,z*w/d.scrollWidth);b.style.zoom=String(z)}};const later=()=>{if(!busy){busy=1;requestAnimationFrame(fit)}};
    addEventListener('load',()=>{fit();setTimeout(fit,400)});addEventListener('resize',later);if(document.fonts)document.fonts.ready.then(later)})();
    """

    /// Marks a page that has `base` and `fit`, so a page read again isn't given them twice.
    static let marker = "jc-standard"

    /// `base` at the top of the head (below the page's own rules in weight, so they win) and `fit` at the
    /// end of the body. Pages that already have them are left alone.
    static func standardized(_ html: String) -> String {
        guard !html.prefix(40_000).contains(marker) else { return html }
        var out = insertingInHead("<style id=\"\(marker)\">\(base)</style>", into: html)
        let script = "<script>\(fit)</script>"
        if let r = out.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
            out.insert(contentsOf: script, at: r.lowerBound)
        } else {
            out += script
        }
        return out
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// A whole page around a body, in the shared look.
    static func page(title: String, body: String) -> String {
        "<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><title>\(escape(title))</title><style>\(css)</style></head>\n<body>\n\(body)\n</body></html>"
    }

    /// The head is near the top; looking no further keeps a page of embedded pictures quick.
    static func insertingInHead(_ tag: String, into html: String) -> String {
        var out = html
        let top = html.prefix(20_000)
        if let m = top.firstMatch(of: /<head(?:\s[^>]*)?>/.ignoresCase()) ?? top.firstMatch(of: /<html(?:\s[^>]*)?>/.ignoresCase())
            ?? top.firstMatch(of: /<!doctype[^>]*>/.ignoresCase()) {
            out.insert(contentsOf: tag, at: m.range.upperBound)
        } else { out = tag + html }
        return out
    }

    /// Before anything else in the page but its doctype, so nothing in it runs ahead of the policy.
    static func withPolicy(_ html: String) -> String {
        let tag = "<meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">"
        var out = html
        if out.hasPrefix("\u{FEFF}") { out.removeFirst() }
        if let m = out.prefixMatch(of: /\s*(?:<!--.*?-->\s*)*<!doctype[^>]*>/.ignoresCase().dotMatchesNewlines()) {
            out.insert(contentsOf: tag, at: m.range.upperBound)
            return out
        }
        return tag + out
    }

    // MARK: Screenshots

    struct Shot { var source: String; var caption: String; var wide: Bool }

    /// A set of pictures with captions; tap one to see it large.
    static func gallery(title: String, intro: String?, shots: [Shot]) -> String {
        var body = "<h1>\(escape(title))</h1>\n"
        if let intro, !intro.isEmpty { body += PageMarkdown.html(intro) }
        let wide = shots.filter(\.wide).count * 2 > shots.count
        body += "<div class=\"jc-shots\(wide ? " wide" : "")\">\n"
        for s in shots {
            let caption = escape(s.caption)
            body += "<figure><img src=\"\(escape(s.source))\" alt=\"\(caption)\"><figcaption>\(caption)</figcaption></figure>\n"
        }
        body += "</div>\n<dialog><img alt=\"\"></dialog>\n"
        body += "<script>const d=document.querySelector('dialog');document.querySelectorAll('figure img').forEach(i=>i.onclick=()=>{d.firstElementChild.src=i.src;d.showModal()});d.onclick=()=>d.close()</script>"
        return page(title: title, body: body)
    }
}

/// Markdown to HTML for Showcase pages: what agents write (headings, lists, task lists, tables, code, quotes,
/// callouts, pictures) plus HTML blocks, which pass through.
enum PageMarkdown {
    static func html(_ markdown: String) -> String {
        let text = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = text.components(separatedBy: "\n")
        // Front matter is for tools, not readers.
        if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---"), end < 40 { lines.removeFirst(end + 1) }
        return blocks(lines[...], depth: 0)
    }

    private static func indent(_ l: String) -> Int {
        var n = 0
        for c in l { if c == " " { n += 1 } else if c == "\t" { n += 4 } else { break } }
        return n
    }
    private static func trimmed(_ l: String) -> String { l.trimmingCharacters(in: .whitespaces) }
    private static func blank(_ l: String) -> Bool { l.allSatisfy(\.isWhitespace) }

    private static func fence(_ l: String) -> (mark: String, info: String)? {
        let t = trimmed(l)
        for c in ["`", "~"] {
            let run = String(t.prefix { String($0) == c })
            if run.count >= 3 {
                let info = trimmed(String(t.dropFirst(run.count)))
                return c == "`" && info.contains("`") ? nil : (run, info)
            }
        }
        return nil
    }
    private static func heading(_ l: String) -> (Int, String)? {
        guard let m = l.wholeMatch(of: /\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*/) else { return nil }
        return (m.output.1.count, String(m.output.2))
    }
    private static func item(_ l: String) -> (indent: Int, ordered: Bool, start: Int, width: Int, text: String)? {
        guard let m = l.wholeMatch(of: /(\s*)([-*+]|\d{1,9}[.)])(\s+)(.*)/) else { return nil }
        if rule(l) { return nil }
        let mark = String(m.output.2)
        return (indent(l), mark.count > 1, Int(mark.dropLast()) ?? 1, m.output.1.count + mark.count + min(m.output.3.count, 4), String(m.output.4))
    }
    private static func rule(_ l: String) -> Bool { l.wholeMatch(of: /\s{0,3}(?:(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,})/) != nil }
    private static func divider(_ l: String) -> Bool {
        l.contains("-") && l.contains("|") && l.wholeMatch(of: /\s*\|?\s*:?-+:?\s*(?:\|\s*:?-+:?\s*)*\|?\s*/) != nil
    }
    private static let blockTags: Set<String> = ["div", "section", "article", "aside", "header", "footer", "main", "nav", "figure", "table", "details",
        "dialog", "form", "p", "ul", "ol", "dl", "pre", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "svg", "video", "audio", "img", "style", "script", "canvas", "center", "blockquote", "picture"]
    private static func opensHTML(_ l: String) -> String? {
        let t = trimmed(l)
        if t.hasPrefix("<!--") { return "!--" }
        guard let m = t.prefixMatch(of: /<\/?([a-zA-Z][a-zA-Z0-9]*)/) else { return nil }
        let tag = m.output.1.lowercased()
        return blockTags.contains(tag) ? tag : nil
    }

    static func blocks(_ lines: ArraySlice<String>, depth: Int) -> String {
        guard depth < 12 else { return "<p>" + inline(lines.joined(separator: " ")) + "</p>" }
        var out = "", i = lines.startIndex
        let end = lines.endIndex
        while i < end {
            let l = lines[i]
            if blank(l) { i += 1; continue }
            if let f = fence(l) {
                var code: [String] = []
                let pad = indent(l)
                i += 1
                while i < end, !(trimmed(lines[i]).hasPrefix(f.mark) && trimmed(lines[i]).allSatisfy { $0 == f.mark.first }) {
                    code.append(String(lines[i].dropFirst(min(pad, indent(lines[i]))))); i += 1
                }
                i += 1
                out += "<pre><code>" + PageTemplate.escape(code.joined(separator: "\n")) + "</code></pre>\n"
                continue
            }
            if let (n, t) = heading(l) { out += "<h\(n)>\(inline(t))</h\(n)>\n"; i += 1; continue }
            if rule(l) { out += "<hr>\n"; i += 1; continue }
            if let tag = opensHTML(l) {
                // To the next blank line; a script, style or picture may hold blank lines, so to its end.
                let close = ["script", "style", "svg", "pre"].contains(tag) ? "</\(tag)" : tag == "!--" ? "-->" : nil
                while i < end {
                    let line = lines[i]
                    if close == nil, blank(line) { break }
                    out += line + "\n"; i += 1
                    if let close, line.lowercased().contains(close) { break }
                }
                continue
            }
            if trimmed(l).hasPrefix(">") {
                var inner: [String] = []
                while i < end, !blank(lines[i]), trimmed(lines[i]).hasPrefix(">") || !startsBlock(lines[i]) {
                    var t = trimmed(lines[i])
                    if t.hasPrefix(">") { t.removeFirst(); if t.hasPrefix(" ") { t.removeFirst() } }
                    inner.append(t); i += 1
                }
                if let m = inner.first?.wholeMatch(of: /\[!(\w+)\]\s*(.*)/) {
                    let kind = m.output.1.lowercased()
                    let label = m.output.2.isEmpty ? kind.capitalized : String(m.output.2)
                    let known = ["warning", "caution", "danger", "tip", "success"].contains(kind) ? " " + kind : ""
                    out += "<div class=\"jc-note\(known)\"><b>\(inline(label))</b>\(blocks(inner.dropFirst(), depth: depth + 1))</div>\n"
                } else {
                    out += "<blockquote>\(blocks(inner[...], depth: depth + 1))</blockquote>\n"
                }
                continue
            }
            if l.contains("|"), i + 1 < end, divider(lines[i + 1]) {
                let head = cells(l)
                let align = cells(lines[i + 1]).map { c -> String in
                    c.hasSuffix(":") ? (c.hasPrefix(":") ? " style=\"text-align:center\"" : " style=\"text-align:right\"") : ""
                }
                func row(_ c: [String], _ tag: String) -> String {
                    "<tr>" + head.indices.map { k in
                        "<\(tag)\(k < align.count ? align[k] : "")>\(k < c.count ? inline(c[k]) : "")</\(tag)>"
                    }.joined() + "</tr>"
                }
                out += "<div class=\"jc-scroll\"><table><thead>\(row(head, "th"))</thead><tbody>"
                i += 2
                while i < end, !blank(lines[i]), lines[i].contains("|") { out += row(cells(lines[i]), "td"); i += 1 }
                out += "</tbody></table></div>\n"
                continue
            }
            if let first = item(l) {
                let tag = first.ordered ? "ol" : "ul"
                out += "<\(tag)\(first.ordered && first.start != 1 ? " start=\"\(first.start)\"" : "")>"
                while i < end, let it = item(lines[i]), it.ordered == first.ordered, it.indent < first.indent + 2, it.indent + 2 > first.indent {
                    var body = [it.text], loose = false
                    i += 1
                    while i < end {
                        if blank(lines[i]) {
                            // A blank line ends the item unless what follows is indented under it.
                            guard let next = lines[i...].first(where: { !blank($0) }), indent(next) >= it.indent + 2 else { break }
                            body.append(""); loose = true; i += 1; continue
                        }
                        let own = indent(lines[i])
                        if own >= it.indent + 2 { body.append(String(lines[i].drop { $0 == "\t" }.dropFirst(lines[i].hasPrefix("\t") ? 0 : min(own, it.width)))); i += 1; continue }
                        if startsBlock(lines[i]) { break }
                        body.append(trimmed(lines[i])); i += 1
                    }
                    var cls = "", box = ""
                    if let m = body[0].prefixMatch(of: /\[([ xX])\]\s+/) {
                        box = "<input type=\"checkbox\" disabled\(m.output.1 == " " ? "" : " checked")>"
                        body[0] = String(body[0][m.range.upperBound...])
                        cls = " class=\"jc-task\""
                    }
                    var inner = blocks(body[...], depth: depth + 1)
                    // A one-paragraph item needs no paragraph of its own.
                    if !loose, inner.hasPrefix("<p>"), let stop = inner.range(of: "</p>\n") {
                        inner = String(inner[inner.index(inner.startIndex, offsetBy: 3)..<stop.lowerBound] + inner[stop.upperBound...])
                    }
                    out += "<li\(cls)>" + (box.isEmpty ? inner : box + "<div>" + inner + "</div>") + "</li>"
                    // Blank lines between items keep the list going.
                    var j = i
                    while j < end, blank(lines[j]) { j += 1 }
                    if j < end, j > i, let next = item(lines[j]), next.ordered == first.ordered, next.indent < first.indent + 2, next.indent + 2 > first.indent { i = j }
                }
                out += "</\(tag)>\n"
                continue
            }
            var para = [l]
            i += 1
            while i < end, !blank(lines[i]), !startsBlock(lines[i]) { para.append(lines[i]); i += 1 }
            let text = para.enumerated().map { n, p in
                n < para.count - 1 && (p.hasSuffix("  ") || p.hasSuffix("\\")) ? trimmed(p.hasSuffix("\\") ? String(p.dropLast()) : p) + "\u{1}" : trimmed(p)
            }.joined(separator: "\n")
            out += "<p>" + inline(text).replacingOccurrences(of: "\u{1}", with: "<br>") + "</p>\n"
        }
        return out
    }

    private static func startsBlock(_ l: String) -> Bool {
        fence(l) != nil || heading(l) != nil || rule(l) || item(l) != nil || trimmed(l).hasPrefix(">") || opensHTML(l) != nil
    }

    private static func cells(_ l: String) -> [String] {
        var t = trimmed(l)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|"), !t.hasSuffix("\\|") { t.removeLast() }
        var out: [String] = [], cur = "", code = false, escaped = false
        for c in t {
            if escaped { cur += c == "|" ? "|" : "\\" + String(c); escaped = false; continue }
            if c == "\\" { escaped = true; continue }
            if c == "`" { code.toggle() }
            if c == "|", !code { out.append(trimmed(cur)); cur = "" } else { cur.append(c) }
        }
        if escaped { cur += "\\" }
        return out + [trimmed(cur)]
    }

    private static let inlineTags: Set<String> = ["a", "abbr", "b", "br", "code", "del", "details", "div", "em", "i", "img", "input", "ins", "kbd", "label", "mark", "p",
        "q", "s", "small", "span", "strong", "sub", "summary", "sup", "time", "u", "wbr", "button", "svg", "path", "video"]

    /// Code, pictures, links, emphasis and the inline HTML tags people use. Anything else in angle
    /// brackets (`Array<String>`) is text.
    static func inline(_ s: String) -> String {
        // Finished pieces wait behind placeholders, so later rules can't reach into them.
        var kept: [String] = []
        func keep(_ html: String) -> String { kept.append(html); return "\u{2}\(kept.count - 1)\u{3}" }
        var t = s.replacingOccurrences(of: "\u{2}", with: "").replacingOccurrences(of: "\u{3}", with: "")
        t.replace(/(`+)(.+?)\1(?!`)/.dotMatchesNewlines()) { m in keep("<code>" + PageTemplate.escape(String(m.output.2).trimmingCharacters(in: .whitespaces)) + "</code>") }
        t.replace(/\\([\\`*_{}\[\]()#+\-.!|<>~])/) { m in keep(PageTemplate.escape(String(m.output.1))) }
        t.replace(/<(https?:\/\/[^\s<>]+)>/) { m in keep("<a href=\"\(PageTemplate.escape(String(m.output.1)))\">\(PageTemplate.escape(String(m.output.1)))</a>") }
        t.replace(/<\/?([a-zA-Z][a-zA-Z0-9]*)\b[^<>]*>/) { m in
            inlineTags.contains(m.output.1.lowercased()) ? keep(String(m.output.0)) : String(m.output.0)
        }
        t = PageTemplate.escape(t).replacingOccurrences(of: "&amp;#", with: "&#")
        t.replace(/&amp;([a-zA-Z]{2,8};)/) { m in "&" + m.output.1 }
        t.replace(/!\[([^\]]*)\]\((?:&lt;(.+?)&gt;|([^\s()]+(?:\([^\s()]*\)[^\s()]*)*))(?:\s+&quot;.*?&quot;)?\)/) { m in
            keep("<img src=\"\(m.output.2 ?? m.output.3 ?? "")\" alt=\"\(m.output.1)\">")
        }
        t.replace(/\[([^\[\]]+)\]\((?:&lt;(.+?)&gt;|([^\s()]+(?:\([^\s()]*\)[^\s()]*)*))(?:\s+&quot;.*?&quot;)?\)/) { m in
            let to = String(m.output.2 ?? m.output.3 ?? "")
            return to.lowercased().hasPrefix("javascript:") ? String(m.output.1) : keep("<a href=\"\(to)\">") + m.output.1 + keep("</a>")
        }
        t.replace(/(^|[^\w\/"=])(https?:\/\/[^\s<>\x{2}\x{3}]*[^\s<>\x{2}\x{3}.,;:!?)'"])/) { m in m.output.1 + keep("<a href=\"\(m.output.2)\">\(m.output.2)</a>") }
        t.replace(/\*\*\*(\S(?:.*?\S)?)\*\*\*/.dotMatchesNewlines()) { m in "<strong><em>\(m.output.1)</em></strong>" }
        t.replace(/\*\*(\S(?:.*?\S)?)\*\*/.dotMatchesNewlines()) { m in "<strong>\(m.output.1)</strong>" }
        t.replace(/\b__(\S(?:.*?\S)?)__\b/.dotMatchesNewlines()) { m in "<strong>\(m.output.1)</strong>" }
        t.replace(/(^|[^\w*])\*([^\s*](?:[^*]*?\S)?)\*(?![\w*])/.dotMatchesNewlines()) { m in "\(m.output.1)<em>\(m.output.2)</em>" }
        t.replace(/\b_(\S(?:[^_]*?\S)?)_\b/.dotMatchesNewlines()) { m in "<em>\(m.output.1)</em>" }
        t.replace(/~~(\S(?:.*?\S)?)~~/.dotMatchesNewlines()) { m in "<del>\(m.output.1)</del>" }
        // Kept pieces can hold others (a link whose text is code).
        for _ in 0..<4 where t.contains("\u{2}") {
            t.replace(/\x{2}(\d+)\x{3}/) { m in Int(m.output.1).flatMap { kept.indices.contains($0) ? kept[$0] : nil } ?? "" }
        }
        return t
    }
}
