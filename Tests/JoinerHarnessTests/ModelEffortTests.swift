import Testing
@testable import JoinerHarness

/// Antigravity's model ids carry their effort ("gemini-4-neon-medium"), and agy 1.5.12 refuses
/// `--effort` next to one ("--effort is not supported for model ...").
@Suite struct ModelEffortTests {
    @Test func antigravityModelsWithAnEffortGetNoEffortFlag() throws {
        let opts = try #require(BuiltinManifests.agy.modelOptions)
        #expect(opts.modelCarriesEffort("gemini-4-neon-medium"))
        #expect(opts.modelCarriesEffort("gemini-4-hydrogen-xhigh"))
        #expect(!opts.modelCarriesEffort("gemini-pro-orchestrator-neon"))
        #expect(!opts.modelCarriesEffort(nil))
    }

    @Test func otherHarnessesKeepTheirEffortFlag() throws {
        let opts = try #require(BuiltinManifests.claude.modelOptions)
        #expect(!opts.modelCarriesEffort("some-model-high"))
    }
}
