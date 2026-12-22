import Foundation
import JoinerProtocol

/// Demo pages for the Showcase (`--demo`).
enum ShowcaseDemo {
    static let relay = SavedPage(id: "demo-relay", title: "Phone relay: two options", path: "phone-relay-two-options.md", kind: .html, size: 6_100,
                                 createdAt: PreviewData.ago(40), updatedAt: PreviewData.ago(3), agentTitle: "Plan", type: "plan",
                                 summary: "Cloudflare or Tailscale, with what each costs and breaks", version: 2,
                                 versions: [.init(number: 2, at: PreviewData.ago(3), size: 6_100), .init(number: 1, at: PreviewData.ago(40), size: 5_200)])

    /// The relay plan in the planning agent's project, and one of each other kind in every project with agents.
    static func pages(_ sessions: [Session]) -> [SavedPage] {
        var plan = relay
        plan.projectID = sessions.first { $0.id == "plan" }?.projectID
        var out = [plan]
        for s in sessions where s.id == "workout-timer" || s.id == "sync-fix" {
            out.append(SavedPage(id: "demo-shots-" + s.id, title: "Rest timer on every phone", path: "rest-timer.html", kind: .html, size: 910_000,
                                 createdAt: PreviewData.ago(18), updatedAt: PreviewData.ago(18), projectID: s.projectID, agentTitle: s.title,
                                 type: "screenshots", summary: "Light, dark and the largest text size"))
            out.append(SavedPage(id: "demo-report-" + s.id, title: "Cold start, before and after", path: "/Users/you/Code/out/cold-start.html", kind: .html,
                                 size: 14_000, createdAt: PreviewData.ago(190), updatedAt: PreviewData.ago(95), projectID: s.projectID, agentTitle: s.title,
                                 type: "report", summary: "Launch went from 1.9 s to 0.8 s on the iPhone 13 mini"))
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

    static func content(_ id: String, version: Int?) -> FilePreview {
        let body = id == relay.id
            ? "<h1>Phone relay: two options</h1><p>The phone has to reach this Mac from anywhere. Both work today.</p><h2>Cloudflare</h2><p>No app on the phone. Traffic passes through their network, encrypted end to end.</p><h2>Tailscale</h2><p>Direct connection, nothing in between. Needs its app on the phone.</p>" + (version == 1 ? "" : "<h2>Recommendation</h2><p>Tailscale only. It is already set up on both phones.</p>")
            : "<h1>Cold start, before and after</h1><table><tr><th>Phone</th><th>Before</th><th>After</th></tr><tr><td>iPhone 13 mini</td><td>1.9 s</td><td>0.8 s</td></tr><tr><td>Pixel 9</td><td>1.4 s</td><td>0.7 s</td></tr></table>"
        return FilePreview(path: "demo.html", kind: .html, mediaType: "text/html", text: """
            <!doctype html><style>:root{color-scheme:light dark}body{font:15px/1.55 -apple-system;margin:0 auto;max-width:720px;padding:26px 22px}\
            h1{font-size:1.6em}h2{font-size:1.15em;margin-top:1.6em}table{border-collapse:collapse;width:100%}td,th{text-align:left;padding:8px 0;border-bottom:1px solid #8884}</style>\(body)
            """)
    }
}

extension Attention {
    func showing(_ page: SavedPage) -> Attention {
        var a = self
        a.pageID = page.id; a.pageTitle = page.title
        return a
    }
}
