import Foundation
import Testing
@testable import JoinerTerminal

// MARK: Pool keys (audit F3, F15): a kept surface is found again by its run, and freed with it.

@Test func runKeysCarryTheReattachGeneration() {
    #expect(TerminalSurfaceCache.key(run: "s1#1", generation: 0) == "s1#1")
    #expect(TerminalSurfaceCache.key(run: "s1#1", generation: 2) == "s1#1#2")
}

@Test func keysBelongToTheirRunOnly() {
    let live: Set<String> = ["s1#1", "s2#3"]
    #expect(TerminalSurfaceCache.key("s1#1", isIn: live))
    #expect(TerminalSurfaceCache.key("s1#1#4", isIn: live))     // a re-attached surface of a live run
    #expect(!TerminalSurfaceCache.key("s1#2", isIn: live))      // restarted: the old run's surface goes
    #expect(!TerminalSurfaceCache.key("s2#30", isIn: live))     // run 30 is not run 3
    #expect(!TerminalSurfaceCache.key("s3#1", isIn: live))      // removed or ended
    #expect(!TerminalSurfaceCache.key("s1#1", isIn: []))
}

@MainActor @Test func releasingUnwantedOnAnEmptyCacheIsHarmless() {
    let cache = TerminalSurfaceCache()
    cache.isWanted = { _ in false }
    cache.releaseUnwanted()
    #expect(cache.count == 0)
}
