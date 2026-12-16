import Foundation
import Testing
@testable import JoinerCore

@Suite struct CommitLatticeMarkdownTests {
    private func sampleDocument(sections: Int) -> String {
        var parts: [String] = ["# Performance Report\n"]
        for i in 0..<sections {
            parts.append("""
            ## Section \(i)

            Here is a realistic paragraph explaining change \(i) in `Sources/JoinerMCP/MCPServer.swift` with **bold** and *italic* runs across multiple words so block boundaries exercise scanning thoroughly.

            ```swift
            func step\(i)(_ x: Int) -> Int {
                // Blank line inside code fence must NOT split the block!

                return x &* \(i + 1)
            }
            ```

            - Bullet one for section \(i)
            - Bullet two for section \(i)

            > Quoted verification note for section \(i).

            | Metric | Before | After |
            | --- | --- | --- |
            | Tokens | 27761 | 665 |

            ---
            """)
        }
        return parts.joined(separator: "\n\n")
    }

    @Test func streamingMatchesFullParseExactly() {
        let doc = sampleDocument(sections: 6)
        let expected = CommitLatticeMarkdown.parseFull(doc)

        var engine = CommitLatticeMarkdown()
        var cursor = doc.startIndex
        while cursor < doc.endIndex {
            let next = doc.index(cursor, offsetBy: 47, limitedBy: doc.endIndex) ?? doc.endIndex
            engine.update(String(doc[..<next]))
            cursor = next
        }
        engine.finalize()

        #expect(engine.fullReparses == 0)
        #expect(engine.committed == expected)
        #expect(engine.committed.contains { if case .codeBlock("swift") = $0.kind { return true }; return false })
        #expect(engine.committed.contains { $0.kind == .table })
        #expect(engine.committed.contains { $0.kind == .list })
        #expect(engine.committed.contains { $0.kind == .blockquote })
    }

    @Test func lateReferenceDefinitionTriggersCleanFallbackReparse() {
        var engine = CommitLatticeMarkdown()
        let p1 = "See [the docs][d] for details.\n\nSecond paragraph.\n\n"
        engine.update(p1)
        #expect(engine.committed.count == 2)
        #expect(engine.fullReparses == 0)

        engine.update(p1 + "[d]: https://example.com\n")
        engine.finalize()
        #expect(engine.fullReparses == 1)
        #expect(engine.committed.count == 3)
    }

    @Test func benchmarkIncrementalStreamingVsFullReparse() {
        let doc = sampleDocument(sections: 20)
        let bytes = Array(doc.utf8)
        // Build 500 progressive streaming snapshots (~50-80 B per token burst).
        let strideSize = max(1, bytes.count / 500)
        var snapshots: [String] = []
        snapshots.reserveCapacity(502)
        var offset = strideSize
        while offset < bytes.count {
            var idx = doc.utf8.index(doc.utf8.startIndex, offsetBy: offset)
            while idx < doc.endIndex && idx.samePosition(in: doc.unicodeScalars) == nil {
                idx = doc.utf8.index(after: idx)
            }
            snapshots.append(String(doc[..<idx]))
            offset += strideSize
        }
        snapshots.append(doc)

        let clock = ContinuousClock()

        let t0 = clock.now
        var lattice = CommitLatticeMarkdown()
        for snap in snapshots { lattice.update(snap) }
        lattice.finalize()
        let incrementalDuration = clock.now - t0

        let t1 = clock.now
        var fullLast: [MarkdownBlock] = []
        for snap in snapshots { fullLast = CommitLatticeMarkdown.parseFull(snap) }
        let naiveDuration = clock.now - t1

        let incMs = Double(incrementalDuration.components.seconds) * 1000.0 + Double(incrementalDuration.components.attoseconds) / 1e15
        let naiveMs = Double(naiveDuration.components.seconds) * 1000.0 + Double(naiveDuration.components.attoseconds) / 1e15
        let perChunkMs = incMs / Double(snapshots.count)
        let speedup = naiveMs / max(0.001, incMs)
        print(String(format: "[PERF] CommitLatticeMarkdown (%d chunks, %d B): incremental=%.2f ms (%.4f ms/chunk) vs naive=%.2f ms (%.1fx faster), blocksParsed=%d vs naive=%d",
                     snapshots.count, bytes.count, incMs, perChunkMs, naiveMs, speedup, lattice.blocksParsed, fullLast.count * snapshots.count))

        #expect(lattice.committed == fullLast)
        #expect(lattice.fullReparses == 0)
        #expect(speedup > 4.0)
        // Must stay vastly under the 8.33 ms 120 Hz frame budget per chunk.
        #expect(perChunkMs < 1.0)
    }

    @Test func tableParserHandlesAlignmentsEscapedPipesAndInlineCode() {
        let raw = """
        | Column | Align | Code |
        | :--- | :---: | ---: |
        | A \\| B | center | `x | y` |
        | Only one |
        """
        let table = MarkdownTable.parse(raw)
        #expect(table != nil)
        #expect(table?.headers == ["Column", "Align", "Code"])
        #expect(table?.alignments == [.left, .center, .right])
        #expect(table?.rows.count == 2)
        #expect(table?.rows[0] == ["A | B", "center", "`x | y`"])
        #expect(table?.rows[1] == ["Only one", "", ""])

        // Prose with a pipe is NOT a table.
        let prose = "Use A | B for bitwise OR.\nSecond line."
        #expect(MarkdownTable.parse(prose) == nil)
        let blocks = CommitLatticeMarkdown.parseFull(prose)
        #expect(blocks.count == 1 && blocks[0].kind == .paragraph)
    }

    @Test func markdownImageExtractionIgnoresCodeSpans() {
        let text = "Here is a shot:\n![Preview](/tmp/shot.png)\nIgnore `![inline](/tmp/no.png)` and ![Space](</tmp/my shot.png>)."
        let res = MarkdownImageRef.extract(from: text)
        #expect(res.images.count == 2)
        #expect(res.images[0] == MarkdownImageRef(alt: "Preview", source: "/tmp/shot.png"))
        #expect(res.images[1] == MarkdownImageRef(alt: "Space", source: "/tmp/my shot.png"))
        #expect(res.cleaned.contains("`![inline](/tmp/no.png)`"))
        #expect(!res.cleaned.contains("![Preview]"))
    }
}
