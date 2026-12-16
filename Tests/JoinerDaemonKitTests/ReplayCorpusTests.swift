import Testing
import Foundation
@testable import JoinerDaemonKit

// The shared terminal replay corpus, Tests/Fixtures/terminal-replay/corpus.json (format and rules in the
// README next to it), through the Mac's screen model: VTScreenModel, one libghostty-vt terminal with no
// scrollback, the model PromptSync reads prompts from and the opt-in attach snapshot comes from.
// The same file runs through Android's TerminalEngine (ReplayCorpusTest.kt) and Windows' jc-term
// (Apps/Windows/crates/jc-term/tests/replay_corpus.rs).
//
//   scripts/with-build-lock.sh xcrun swift test --no-parallel --filter ReplayCorpusTests
//
// VTScreenModel has no cursor accessor, so `cursor` in an expectation is not checked here. Cases that
// need a width or cursor check on the Mac write a marker at an absolute position instead (see
// unicode.wide-emoji-and-wrap).

private struct ReplayCorpusFile: Decodable {
    let version: Int
    let cases: [ReplayCorpusCase]
}

private struct ReplayCorpusCase: Decodable {
    let name: String
    let cols: Int
    let rows: Int
    let steps: [ReplayCorpusStep]
    let skip: [String: String]?
}

private struct ReplayCorpusSize: Decodable {
    let cols: Int
    let rows: Int
}

private struct ReplayCorpusExpect: Decodable {
    let lines: [String]
    /// [row, column], zero based. Not read by this harness (see above).
    let cursor: [Int]?
}

private struct ReplayCorpusStep: Decodable {
    /// The chunks to feed, in order: one string, or a list that keeps a recording's read boundaries.
    let feed: [String]?
    let resize: ReplayCorpusSize?
    let expect: ReplayCorpusExpect?

    private enum CodingKeys: String, CodingKey { case feed, resize, expect }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let one = try? c.decode(String.self, forKey: .feed) {
            feed = [one]
        } else {
            feed = try c.decodeIfPresent([String].self, forKey: .feed)
        }
        resize = try c.decodeIfPresent(ReplayCorpusSize.self, forKey: .resize)
        expect = try c.decodeIfPresent(ReplayCorpusExpect.self, forKey: .expect)
    }
}

private enum ReplayCorpusFeedMode: String {
    /// Each chunk as one PTY read.
    case whole
    /// One byte per read: every escape sequence and UTF-8 character is split at every point.
    case bytes
}

private enum ReplayCorpus {
    static let platform = "mac"
    static let platforms: Set<String> = ["mac", "ios", "android", "windows"]
    static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/terminal-replay/corpus.json")

    static func load() throws -> ReplayCorpusFile {
        try JSONDecoder().decode(ReplayCorpusFile.self, from: Data(contentsOf: url))
    }

    /// Rows top to bottom with trailing spaces trimmed and trailing blank rows dropped: the formatter
    /// behind `screenText()` always drops trailing blank lines, so expectations may leave them out.
    static func normalize(_ lines: [String]) -> [String] {
        var out = lines.map { line -> String in
            var s = Array(line.unicodeScalars)
            while s.last == " " { s.removeLast() }
            return String(String.UnicodeScalarView(s))
        }
        while out.last?.isEmpty == true { out.removeLast() }
        return out
    }

    static func screen(_ m: VTScreenModel) -> [String] {
        normalize(m.screenText().unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(String.UnicodeScalarView($0)) })
    }

    /// Compared scalar by scalar, as Kotlin and Rust compare strings. Swift's `==` would call "e" plus
    /// U+0301 equal to "é".
    static func same(_ a: [String], _ b: [String]) -> Bool {
        a.map { Array($0.unicodeScalars) } == b.map { Array($0.unicodeScalars) }
    }

    static func feed(_ m: VTScreenModel, _ chunk: String, _ mode: ReplayCorpusFeedMode) {
        let data = Data(chunk.utf8)
        switch mode {
        case .whole: m.feed(data)
        case .bytes: for b in data { m.feed(Data([b])) }
        }
    }

    /// Runs one case; one message per checkpoint that didn't match. With `snapshots`, every checkpoint
    /// also feeds `attachSnapshot()` into a fresh model of the same size and expects the same screen.
    static func run(_ c: ReplayCorpusCase, mode: ReplayCorpusFeedMode, snapshots: Bool = false) -> [String] {
        guard let m = VTScreenModel(cols: c.cols, rows: c.rows) else { return ["\(c.name): VTScreenModel did not start"] }
        var cols = c.cols, rows = c.rows
        var failures: [String] = []
        for (i, step) in c.steps.enumerated() {
            for chunk in step.feed ?? [] { feed(m, chunk, mode) }
            if let r = step.resize {
                m.resize(cols: r.cols, rows: r.rows)
                cols = r.cols; rows = r.rows
            }
            guard let e = step.expect else { continue }
            let at = "\(c.name) [\(mode.rawValue)] step \(i)"
            let got = screen(m)
            let want = normalize(e.lines)
            if !same(got, want) {
                failures.append("\(at): want \(want.debugDescription) got \(got.debugDescription)")
            }
            guard snapshots else { continue }
            guard let snap = m.attachSnapshot() else {
                failures.append("\(at): no attach snapshot")
                continue
            }
            guard let fresh = VTScreenModel(cols: cols, rows: rows) else {
                failures.append("\(at): VTScreenModel did not start for the snapshot")
                continue
            }
            fresh.feed(snap)
            let repainted = screen(fresh)
            if !same(repainted, got) {
                failures.append("\(at): snapshot repaints \(repainted.debugDescription), the screen was \(got.debugDescription)")
            }
        }
        return failures
    }

    static func check(mode: ReplayCorpusFeedMode, snapshots: Bool = false) throws -> (ran: Int, failures: [String]) {
        let corpus = try load()
        var ran = 0
        var failures: [String] = []
        for c in corpus.cases where c.skip?[platform] == nil {
            ran += 1
            failures += run(c, mode: mode, snapshots: snapshots)
        }
        return (ran, failures)
    }
}

@Suite struct ReplayCorpusTests {
    @Test func corpusIsWellFormed() throws {
        let corpus = try ReplayCorpus.load()
        #expect(corpus.version == 1)
        #expect(!corpus.cases.isEmpty)
        var names = Set<String>()
        for c in corpus.cases {
            #expect(names.insert(c.name).inserted, "duplicate case \(c.name)")
            // The phones take sizes from the Mac's size report only inside these bounds
            // (TerminalEngine.applyReportedSize on iPhone, TerminalEngine.csi 't' on Android).
            #expect((10...1000).contains(c.cols) && (4...1000).contains(c.rows), "\(c.name): size outside what the phones accept")
            for key in c.skip?.keys ?? [:].keys {
                #expect(ReplayCorpus.platforms.contains(key), "\(c.name): unknown platform \(key) in skip")
            }
            var rows = c.rows
            var checkpoints = 0
            for (i, step) in c.steps.enumerated() {
                let kinds = [step.feed != nil, step.resize != nil, step.expect != nil].filter { $0 }.count
                #expect(kinds == 1, "\(c.name) step \(i): exactly one of feed, resize or expect")
                if let r = step.resize {
                    #expect((10...1000).contains(r.cols) && (4...1000).contains(r.rows), "\(c.name) step \(i): resize outside what the phones accept")
                    rows = r.rows
                }
                if let e = step.expect {
                    checkpoints += 1
                    #expect(e.lines.count <= rows, "\(c.name) step \(i): more lines than rows")
                    #expect(e.cursor == nil || e.cursor?.count == 2, "\(c.name) step \(i): cursor is [row, column]")
                    #expect(e.lines.allSatisfy { $0.unicodeScalars.last != " " }, "\(c.name) step \(i): expected lines carry no trailing spaces")
                }
            }
            #expect(checkpoints > 0, "\(c.name): no expect step")
        }
    }

    @Test func screensMatchFedWhole() throws {
        let (ran, failures) = try ReplayCorpus.check(mode: .whole)
        #expect(ran > 0)
        #expect(failures.isEmpty, "\(failures.count) mismatches:\n\(failures.joined(separator: "\n"))")
    }

    @Test func screensMatchFedByteByByte() throws {
        let (ran, failures) = try ReplayCorpus.check(mode: .bytes)
        #expect(ran > 0)
        #expect(failures.isEmpty, "\(failures.count) mismatches:\n\(failures.joined(separator: "\n"))")
    }

    /// The opt-in attach path (JOINER_SCREEN_MODEL=vt) hands a new terminal `attachSnapshot()` instead
    /// of replayed bytes. At every checkpoint it must repaint the screen the model holds.
    @Test func attachSnapshotRepaintsEveryCheckpoint() throws {
        let (ran, failures) = try ReplayCorpus.check(mode: .whole, snapshots: true)
        #expect(ran > 0)
        #expect(failures.isEmpty, "\(failures.count) mismatches:\n\(failures.joined(separator: "\n"))")
    }
}
