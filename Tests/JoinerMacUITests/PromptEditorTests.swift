import AppKit
import SwiftUI
import Testing
@testable import JoinerMacUI

/// The launcher's message box with a long pasted prompt: it stops growing at its cap and the text
/// scrolls inside it, clipped, instead of drawing over the rows below.
@MainActor
@Suite struct PromptEditorTests {
    private struct Sheet: View {
        @State var text: String
        @FocusState private var focus: Bool
        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                LauncherPromptBox(text: $text, focus: $focus, placeholder: "What should it plan? (optional)") {}
                Text("Options: model and effort")
                Spacer(minLength: 0)
            }
            .padding(18)
            .frame(width: 560, height: 520, alignment: .top)
        }
    }

    private static let longPrompt: String = {
        let para = String(repeating: "Read the plan and split the work across agents so no two touch the same files. ", count: 6)
        return (0..<6).map { _ in para }.joined(separator: "\n\n")
            + "\n\n/Users/someone/Websites/SomeProject/Sources/SomeVeryLongModuleName/AndAnotherFolder/WithAFileNameThatGoesOnAndOnAndOn.swift"
            + "\n/private/tmp/claude-501/-Users-someone-Websites-SomeProject/0123456789abcdef0123456789abcdef/scratchpad/wave/RULES.md"
    }()

    private func host(_ text: String) -> NSHostingView<Sheet> {
        let host = NSHostingView(rootView: Sheet(text: text))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = host
        // Two passes: the hidden measuring text reports its height, then the box follows it.
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        return host
    }

    private func find<T: NSView>(_ type: T.Type, in v: NSView) -> T? {
        if let t = v as? T { return t }
        for s in v.subviews { if let t = find(type, in: s) { return t } }
        return nil
    }

    @Test func longPromptIsCappedAndClipped() throws {
        let host = host(Self.longPrompt)
        let scroll = try #require(find(NSScrollView.self, in: host))
        let textView = try #require(find(NSTextView.self, in: host))
        let scrollFrame = scroll.convert(scroll.bounds, to: host)

        // The editor stops at the cap, and nothing in the sheet got wider.
        #expect(scrollFrame.height <= LauncherPromptBox.maxHeight + 0.5)
        #expect(scrollFrame.height >= LauncherPromptBox.maxHeight - 0.5)
        #expect(host.fittingSize.width <= 560.5)
        // The text is taller than the box, so it scrolls inside it, and the clip view clips it.
        #expect(textView.frame.height > scrollFrame.height)
        #expect(scroll.contentView.clipsToBounds)
        #expect(textView.enclosingScrollView === scroll)
        // Long paths wrap: the text is no wider than the space it's shown in.
        #expect(textView.frame.width <= scroll.contentView.bounds.width + 0.5)
        // The scroll view sits inside the 18 pt sheet padding plus the box's own 11 pt inset.
        #expect(scrollFrame.maxY <= 18 + 11 + LauncherPromptBox.maxHeight + 0.5)

        try save(host, "launcher-long.png")
    }

    @Test func shortPromptStaysSmall() throws {
        let host = host("Fix the login bug.")
        let scroll = try #require(find(NSScrollView.self, in: host))
        #expect(scroll.convert(scroll.bounds, to: host).height < 40)
        try save(host, "launcher-short.png")
    }

    private func save(_ host: NSView, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["JOINER_SNAPSHOT_DIR"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }
}
