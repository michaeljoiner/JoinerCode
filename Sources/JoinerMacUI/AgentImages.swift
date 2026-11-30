import Foundation
import JoinerProtocol
import JoinerCore

/// One picture in an agent's Images panel: one the owner attached, or one the agent produced or
/// looked at (a simulator or emulator screenshot from JoinerCode's tools, an image file it read).
struct AgentImage: Identifiable, Hashable, Sendable {
    enum Source: String, Hashable, Sendable {
        /// Attached by the owner: the composer, or a picture pasted into the agent's own prompt.
        case owner
        /// The agent read it or a tool of its own returned it.
        case agent
        /// A simulator or emulator screenshot from JoinerCode's device tools.
        case simulator

        var title: String {
            switch self {
            case .owner: "You"
            case .agent: "Agent"
            case .simulator: "Simulator"
            }
        }

        var symbol: String {
            switch self {
            case .owner: "person.fill"
            case .agent: "sparkle"
            case .simulator: "iphone"
            }
        }
    }

    enum Content: Hashable, Sendable {
        /// A file on this Mac.
        case file(String)
        /// An image inside the agent's transcript, fetched with `Command.readableImage`.
        case transcript(ReadableImage)
    }

    let source: Source
    let content: Content
    let at: Date
    /// The transcript turn it came from (nil for a message still on its way).
    var turnID: String?
    /// The transcript's copy of a file the agent read, for when the file is gone.
    var copy: ReadableImage?

    var id: String {
        switch content {
        case .file(let p): "f:" + p
        case .transcript(let i): "t:" + i.id
        }
    }

    var path: String? { if case .file(let p) = content { p } else { nil } }

    /// Width over height when known before loading, so the grid doesn't jump.
    var aspect: Double? {
        guard case .transcript(let i) = content, let w = i.width, let h = i.height, w > 0, h > 0 else { return nil }
        return Double(w) / Double(h)
    }
}

/// Builds an agent's image list from its transcript turns. Pure and value typed, so it is tested
/// without a daemon. Newest first, each picture once.
enum AgentImageList {
    /// At most this many, newest kept.
    static let limit = 300

    /// The pictures in `turns` plus those in messages the composer `sent` that the transcript doesn't
    /// show yet.
    static func build(_ turns: [ReadableTurn]) -> [AgentImage] {
        let owned = ReadableAttachments.ownerImages(in: turns)
        var out: [AgentImage] = []
        for t in turns { out.append(contentsOf: images(in: t, owned: owned)) }
        return newestFirst(out)
    }

    /// Sorted newest first, each id once (the earliest sighting keeps its place and source).
    static func newestFirst(_ list: [AgentImage]) -> [AgentImage] {
        var seen = Set<String>()
        let firsts = list.sorted { $0.at < $1.at }.filter { seen.insert($0.id).inserted }
        return Array(firsts.reversed().prefix(limit))
    }

    /// What one turn adds.
    static func images(in t: ReadableTurn, owned: Set<String>) -> [AgentImage] {
        switch t.kind {
        case .owner:
            let files = ReadableAttachments.split(t.text).paths.map {
                AgentImage(source: .owner, content: .file($0), at: t.at, turnID: t.id)
            }
            let pasted = (t.images ?? []).map { AgentImage(source: .owner, content: .transcript($0), at: t.at, turnID: t.id) }
            return files + pasted
        case .event where t.event?.style == .command:
            return ReadableAttachments.split(t.text).paths.map {
                AgentImage(source: .owner, content: .file($0), at: t.at, turnID: t.id)
            }
        case .tool:
            guard !t.failed, t.streaming != true else { return [] }
            // Reading back a picture the owner attached shows it under "You" already.
            if ReadableAttachments.readsOwnerImage(t, owned: owned) { return [] }
            let source = source(tool: t.tool)
            // An image file the agent read: the file itself, so it can be dragged and revealed.
            if let p = t.call?.path, p.hasPrefix("/"), ReadableAttachments.isImage(p), isRead(t.tool) {
                return [AgentImage(source: source, content: .file(p), at: t.at, turnID: t.id, copy: t.images?.first)]
            }
            return (t.images ?? []).map { AgentImage(source: source, content: .transcript($0), at: t.at, turnID: t.id) }
        default:
            return []
        }
    }

    /// JoinerCode's device tools (`mcp__joinercode__sim_screenshot`, `emu_screenshot`, any other
    /// `sim_` or `emu_` tool that returns a picture) count as the simulator; anything else as the agent.
    static func source(tool: String?) -> AgentImage.Source {
        let name = (tool ?? "").lowercased()
        let bare = name.components(separatedBy: "__").last.flatMap { $0.components(separatedBy: ".").last } ?? name
        return bare.hasPrefix("sim_") || bare.hasPrefix("emu_") ? .simulator : .agent
    }

    static func isRead(_ tool: String?) -> Bool {
        ["read", "read_file", "view", "view_image"].contains((tool ?? "").lowercased())
    }

    /// Of `list`, the ids not in `seen`: what arrived since the panel was last looked at.
    static func unseen(_ list: [AgentImage], seen: Set<String>) -> Int {
        list.count { !seen.contains($0.id) }
    }
}
