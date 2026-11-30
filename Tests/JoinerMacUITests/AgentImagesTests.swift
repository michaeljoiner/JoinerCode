import AppKit
import SwiftUI
import Testing
import JoinerProtocol
import JoinerCore
import JoinerTerminal
@testable import JoinerMacUI

/// The Images panel's list: what counts as the owner's, the agent's or the simulator's, newest first,
/// each once; the feed's "new since you looked" count; and handing a picture to the message box.
@MainActor
@Suite struct AgentImagesTests {
    static let attachments = "/Users/me/Library/Application Support/JoinerCode/attachments"
    static func at(_ minutes: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60) }

    static func owner(_ id: String, _ text: String, _ m: Double, images: [ReadableImage]? = nil) -> ReadableTurn {
        ReadableTurn(id: id, kind: .owner, text: text, at: at(m), images: images)
    }

    static func tool(_ id: String, _ name: String, _ m: Double, path: String? = nil, images: [ReadableImage]? = nil,
                     failed: Bool = false, output: String? = nil) -> ReadableTurn {
        ReadableTurn(id: id, kind: .tool, text: "Used \(name)", failed: failed, at: at(m), tool: name, images: images,
                     call: ReadableToolCall(input: path, path: path, output: output))
    }

    static let shot = ReadableImage(id: "img-1", mediaType: "image/png", width: 390, height: 844)
    static let shot2 = ReadableImage(id: "img-2", mediaType: "image/png", width: 1280, height: 800)

    @Test func sourcesAndOrder() {
        let mine = "\(Self.attachments)/paste-1.png"
        let turns = [
            Self.owner("o1", "Here is the bug \(mine.replacingOccurrences(of: " ", with: "\\ "))", 1),
            // The agent reading the owner's attachment: already under "You".
            Self.tool("t1", "Read", 2, path: mine, images: [ReadableImage(id: "img-0", mediaType: "image/png")]),
            Self.tool("t2", "mcp__joinercode__sim_screenshot", 3, images: [Self.shot]),
            Self.tool("t3", "Read", 4, path: "/tmp/design/mock.png", images: [Self.shot2]),
            Self.tool("t4", "mcp__joinercode__emu_screenshot", 5, images: [ReadableImage(id: "img-3", mediaType: "image/png")], failed: true),
            Self.tool("t5", "Bash", 6, path: nil, output: "done"),
            Self.owner("o2", "Pasted into the prompt", 7, images: [ReadableImage(id: "img-4", mediaType: "image/jpeg")]),
        ]
        let list = AgentImageList.build(turns)
        #expect(list.map(\.id) == ["t:img-4", "f:/tmp/design/mock.png", "t:img-1", "f:" + mine])
        #expect(list.map(\.source) == [.owner, .agent, .simulator, .owner])
        // A file the agent read keeps the transcript's copy for when the file is gone.
        #expect(list[1].copy == Self.shot2)
        #expect(list[2].aspect == 390.0 / 844.0)
    }

    @Test func eachPictureOnceAtItsFirstSighting() {
        let p = "\(Self.attachments)/a.png"
        let turns = [Self.owner("o1", "look \"\(p)\"", 1), Self.owner("o2", "again \"\(p)\"", 9)]
        let list = AgentImageList.build(turns)
        #expect(list.count == 1 && list[0].at == Self.at(1) && list[0].turnID == "o1")
    }

    @Test func deviceToolsCountAsTheSimulator() {
        #expect(AgentImageList.source(tool: "mcp__joinercode__sim_screenshot") == .simulator)
        #expect(AgentImageList.source(tool: "mcp__joiner__emu_screenshot") == .simulator)
        #expect(AgentImageList.source(tool: "joinercode.sim_tap") == .simulator)
        #expect(AgentImageList.source(tool: "mcp__joinercode__browser_screenshot") == .agent)
        #expect(AgentImageList.source(tool: "Read") == .agent)
        #expect(AgentImageList.source(tool: nil) == .agent)
    }

    @Test func listIsCapped() {
        let turns = (0..<(AgentImageList.limit + 20)).map {
            Self.tool("t\($0)", "mcp__joinercode__sim_screenshot", Double($0), images: [ReadableImage(id: "i\($0)", mediaType: "image/png")])
        }
        let list = AgentImageList.build(turns)
        #expect(list.count == AgentImageList.limit)
        #expect(list.first?.id == "t:i\(AgentImageList.limit + 19)")
    }

    @Test func feedCountsOnlyWhatArrivesAfterTheFirstLoad() {
        let feed = AgentImageFeed(sessionID: "s1")
        feed.apply(ReadableTurnsPage(available: true, turns: [Self.tool("t1", "mcp__joinercode__sim_screenshot", 1, images: [Self.shot])],
                                     hasEarlier: true), first: true)
        #expect(feed.images.count == 1 && feed.unseen == 0 && feed.hasEarlier)
        feed.apply(ReadableTurnsPage(available: true, turns: [
            Self.tool("t1", "mcp__joinercode__sim_screenshot", 1, images: [Self.shot]),
            Self.tool("t2", "Read", 2, path: "/tmp/b.png", images: [Self.shot2]),
            Self.tool("t3", "Bash", 3, output: String(repeating: "x", count: 5000)),
        ]), first: false)
        #expect(feed.images.map(\.id) == ["f:/tmp/b.png", "t:img-1"])
        #expect(feed.unseen == 1)
        feed.markSeen()
        #expect(feed.unseen == 0)
        // A transcript that can't be read lists nothing and says so.
        let none = AgentImageFeed(sessionID: "s2")
        none.apply(ReadableTurnsPage(available: false, reason: "no transcript"), first: true)
        #expect(none.available == false && none.images.isEmpty)
    }

    @Test func feedHoldsOnlyWhatItNeeds() {
        #expect(AgentImageFeed.lightened(Self.tool("t", "Bash", 1, output: "long output")) == nil)
        #expect(AgentImageFeed.lightened(ReadableTurn(id: "a", kind: .agent, text: "hi /tmp/x.png")) == nil)
        let kept = AgentImageFeed.lightened(Self.tool("t", "Read", 1, path: "/tmp/x.png", output: "binary"))
        #expect(kept?.call?.path == "/tmp/x.png" && kept?.call?.output == nil)
        #expect(AgentImageFeed.lightened(Self.owner("o", "no paths here", 1)) == nil)
    }

    @Test func transcriptPicturesBecomeFiles() throws {
        #expect(AgentImageCache.safeName("img/1:2") == "img_1_2")
        #expect(AgentImageCache.fileExtension("image/jpeg") == "jpg")
        #expect(AgentImageCache.fileExtension("image/x-unknown") == "png")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AgentImagesTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s/one.png")
        #expect(AgentImageCache.write(base64: Data([1, 2, 3]).base64EncodedString(), to: url) == url)
        #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
        #expect(AgentImageCache.write(base64: "", to: dir.appendingPathComponent("empty.png")) == nil)
    }

    @Test func thumbnailsDecodeFromFilesAndAreCached() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AgentImagesTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try ImagesPanelSnapshots.sample(in: dir, name: "big", size: CGSize(width: 2000, height: 1000), hue: 0.6)
        let cache = AgentImageCache(folder: dir)
        let image = AgentImage(source: .agent, content: .file(url.path), at: .now)
        let thumb = try #require(await cache.thumbnail(image, session: "s", store: nil))
        #expect(max(thumb.size.width, thumb.size.height) <= CGFloat(AgentImageCache.thumbPixels))
        #expect(cache.cachedThumbnail(image, session: "s") === thumb)
        // A missing file with no transcript copy has no thumbnail.
        #expect(await cache.thumbnail(AgentImage(source: .agent, content: .file("/nonexistent.png"), at: .now), session: "s", store: nil) == nil)
    }
}

/// The window's image viewer: which picture it shows, stepping through the grid's order with
/// wraparound, and what it refuses to open.
@Suite struct ImageViewerStateTests {
    static func list(_ n: Int) -> [AgentImage] {
        (0..<n).map { AgentImage(source: .agent, content: .file("/tmp/v\($0).png"), at: Date(timeIntervalSince1970: Double(1000 - $0))) }
    }

    @Test func opensOnTheTappedPicture() throws {
        let images = Self.list(12)
        let state = try #require(ImageViewerState(session: "s", images: images, selected: images[2].id))
        #expect(state.index == 2 && state.current == images[2])
        #expect(state.position == "3 of 12")
        #expect(state.canStep)
    }

    @Test func stepsInGridOrderAndWrapsAtBothEnds() throws {
        let images = Self.list(4)
        var state = try #require(ImageViewerState(session: "s", images: images, selected: images[0].id))
        state.step(1)
        #expect(state.current == images[1] && state.position == "2 of 4")
        state.step(-1)
        state.step(-1)
        #expect(state.index == 3 && state.position == "4 of 4")
        state.step(1)
        #expect(state.index == 0)
        state.step(9)
        #expect(state.index == 1)
        state.step(-6)
        #expect(state.index == 3)
    }

    @Test func emptyOrUnknownPictureOpensNothing() {
        #expect(ImageViewerState(session: "s", images: [], selected: "f:/tmp/v0.png") == nil)
        #expect(ImageViewerState(session: "s", images: Self.list(3), selected: "f:/tmp/missing.png") == nil)
        #expect(ImageViewerState.wrapped(5, count: 0) == 0)
    }

    @Test func singlePictureStaysPut() throws {
        let images = Self.list(1)
        var state = try #require(ImageViewerState(session: "s", images: images, selected: images[0].id))
        #expect(!state.canStep && state.neighbors.isEmpty && state.position == "1 of 1")
        state.step(1)
        state.step(-1)
        #expect(state.index == 0)
    }

    @Test func neighborsAreDecodedAhead() throws {
        let images = Self.list(5)
        let mid = try #require(ImageViewerState(session: "s", images: images, selected: images[0].id))
        #expect(mid.neighbors == [images[1], images[4]])
        let two = Self.list(2)
        let pair = try #require(ImageViewerState(session: "s", images: two, selected: two[0].id))
        #expect(pair.neighbors == [two[1]])
    }
}

/// The Images panel and its header badge at 1440 x 900, dark, with sample pictures. Writes
/// `win-images-*.png` only when JOINER_SNAPSHOT_DIR is set.
@MainActor
@Suite(.serialized) struct ImagesPanelSnapshots {
    typealias F = OverviewFixtures
    typealias W = WindowSnapshots
    static let sid: SessionID = "b-reader"

    /// A PNG with a few blocks of color, standing in for a screenshot.
    static func sample(in dir: URL, name: String, size: CGSize, hue: CGFloat) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(hue: hue, saturation: 0.35, brightness: 0.18, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()
        let w = size.width, h = size.height
        NSColor(hue: hue, saturation: 0.6, brightness: 0.85, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: w * 0.08, y: h * 0.62, width: w * 0.84, height: h * 0.26), xRadius: w * 0.04, yRadius: w * 0.04).fill()
        NSColor(white: 0.92, alpha: 1).setFill()
        for i in 0..<4 {
            NSBezierPath(roundedRect: NSRect(x: w * 0.08, y: h * (0.48 - Double(i) * 0.1), width: w * (0.84 - Double(i) * 0.12), height: h * 0.04),
                         xRadius: h * 0.02, yRadius: h * 0.02).fill()
        }
        NSColor(hue: (hue + 0.5).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: w * 0.7, y: h * 0.06, width: min(w, h) * 0.16, height: min(w, h) * 0.16)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let url = dir.appendingPathComponent(name + ".png")
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
        return url
    }

    static func seed(unseen: Int) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ImagesPanelSnapshots", isDirectory: true)
        let now = Date()
        func ago(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }
        let phone = CGSize(width: 390, height: 844), wide = CGSize(width: 1280, height: 800)
        let list: [AgentImage] = [
            AgentImage(source: .simulator, content: .file(try sample(in: dir, name: "shot-share", size: phone, hue: 0.58).path), at: ago(1)),
            AgentImage(source: .simulator, content: .file(try sample(in: dir, name: "shot-se", size: phone, hue: 0.08).path), at: ago(4)),
            AgentImage(source: .agent, content: .file(try sample(in: dir, name: "mock", size: wide, hue: 0.75).path), at: ago(9)),
            AgentImage(source: .owner, content: .file(try sample(in: dir, name: "paste", size: CGSize(width: 1000, height: 700), hue: 0.33).path), at: ago(15)),
            AgentImage(source: .simulator, content: .file(try sample(in: dir, name: "shot-dark", size: phone, hue: 0.95).path), at: ago(22)),
            AgentImage(source: .owner, content: .file(try sample(in: dir, name: "sketch", size: CGSize(width: 800, height: 800), hue: 0.15).path),
                       at: ago(60 * 26)),
        ]
        AgentImageCenter.shared.seeded(sid, list, unseen: unseen)
    }

    @Test func panelAndBadge() async throws {
        guard W.dir != nil else { return }
        try Self.seed(unseen: 0)
        let panel = await W.host(.project(F.bible.id), width: 1440, height: 900, agent: Self.sid) { m in m.panels[F.bible.id] = .images }
        await UIPump.pump(1.0)
        try await W.shoot(panel, "images-panel")
        try Self.seed(unseen: 3)
        let badge = await W.host(.project(F.bible.id), width: 1440, height: 900, agent: Self.sid)
        #expect(AgentImageCenter.shared.feed(for: Self.sid, store: badge.model.store).unseen == 3)
        try await W.shoot(badge, "images-badge")
    }

    /// A picture open in the window's viewer, over the Images panel, third of six.
    @Test func viewerOverTheWindow() async throws {
        guard W.dir != nil else { return }
        try Self.seed(unseen: 0)
        let h = await W.host(.project(F.bible.id), width: 1440, height: 900, agent: Self.sid) { m in m.panels[F.bible.id] = .images }
        let list = AgentImageCenter.shared.feed(for: Self.sid, store: h.model.store).images
        AgentImageCenter.shared.viewer = ImageViewerState(session: Self.sid, images: list, selected: list[2].id)
        defer { AgentImageCenter.shared.viewer = nil }
        await UIPump.pump(1.5)
        try await W.shoot(h, "image-viewer")
        let phone = await W.host(.project(F.bible.id), width: 1440, height: 900, agent: Self.sid) { m in m.panels[F.bible.id] = .images }
        AgentImageCenter.shared.viewer = ImageViewerState(session: Self.sid, images: list, selected: list[0].id)
        await UIPump.pump(1.5)
        try await W.shoot(phone, "image-viewer-phone")
    }

    /// Settings' terminal card, with the included fonts named in their own faces.
    @Test func settingsFonts() async throws {
        guard let dir = W.dir else { return }
        BundledFonts.register(from: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Fonts"))
        let view = TerminalStyleSettingsCard().frame(width: 640).padding(20).background(Color(white: 0.11))
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 560)
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 680, height: 560), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        await UIPump.pump(1.0)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("settings-fonts.png"))
        window.contentView = nil
        window.orderOut(nil)
    }
}
