import Testing
import Foundation
import SQLite3
@testable import JoinerIntegration
import JoinerProtocol

/// agy's step database, synthetic: paging back past the steps first served, and refetches that read
/// only what is new.
@Suite struct AgyPagingTests {
    static func makeSteps(_ path: String, from: Int, to: Int, text: (Int) -> String = { "prompt \($0)" }) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, metadata BLOB, step_payload BLOB)",
                     nil, nil, nil)
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO steps VALUES (?1, 14, 3, ?2, ?3)", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for i in from..<to {
            let meta = AgyTranscriptTests.bytes(1, AgyTranscriptTests.num(1, 1_791_406_457))
            let payload = AgyTranscriptTests.bytes(19, AgyTranscriptTests.str(2, text(i)))
            sqlite3_bind_int64(stmt, 1, Int64(i))
            _ = meta.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), transient) }
            _ = payload.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), transient) }
            sqlite3_step(stmt)
            sqlite3_reset(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    @Test func pagesBackPast400StepsAndRefetchesOnlyWhatIsNew() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "agyp\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "conv.db").path
        try Self.makeSteps(path, from: 0, to: 1000)

        // First look: the newest 400 steps.
        let first = AgyTranscript.turns(dbPath: path)
        #expect(first.count == AgyTranscript.firstSteps && first.first?.id == "agy-600" && first.last?.id == "agy-999")

        // Paging back from the oldest served turn reaches the first step.
        var held = first
        var pages = 0
        var more = true
        while more, pages < 20, let oldest = held.first?.id {
            let page = try #require(AgyTranscript.earlier(dbPath: path, before: oldest, limit: 150))
            held = page.turns + held
            more = page.hasEarlier == true
            pages += 1
        }
        #expect(!more && held.count == 1000 && held.first?.text == "prompt 0")
        #expect(held.map(\.id) == (0..<1000).map { "agy-\($0)" })

        // New steps and a rewritten recent step show up; older steps are kept, not reread.
        try Self.makeSteps(path, from: 995, to: 1010) { "step \($0) again" }
        let next = AgyTranscript.turns(dbPath: path)
        #expect(next.count == 410 && next.last?.text == "step 1009 again")
        #expect(next.first { $0.id == "agy-998" }?.text == "step 998 again")
        // A step outside the reread window that changed stays as first read (it isn't reread).
        try Self.makeSteps(path, from: 700, to: 701) { _ in "changed long ago" }
        #expect(AgyTranscript.turns(dbPath: path).first { $0.id == "agy-700" }?.text == "prompt 700")

        // Search reads every step.
        #expect(AgyTranscript.allTurns(dbPath: path)?.count == 1010)
        #expect(AgyTranscript.stepIndex("agy-12-t") == 12 && AgyTranscript.stepIndex("x-1") == nil)
        #expect(AgyTranscript.earlier(dbPath: path, before: "other", limit: 10) == nil)
    }
}
