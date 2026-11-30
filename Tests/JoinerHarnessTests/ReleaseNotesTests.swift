import Foundation
import Testing
import JoinerProtocol
@testable import JoinerHarness

@Suite struct ReleaseNotesTests {
    @Test func repoFromNpmMetadata() {
        let pi = Data(#"{"repository":{"type":"git","url":"git+https://github.com/badlogic/pi-mono.git","directory":"packages/coding-agent"}}"#.utf8)
        let r = ReleaseNotesParser.githubRepo(npmLatest: pi)
        #expect(r?.repo == "badlogic/pi-mono")
        #expect(r?.changelogPath == "packages/coding-agent/CHANGELOG.md")
        let plain = Data(#"{"repository":"github:owner/name"}"#.utf8)
        #expect(ReleaseNotesParser.githubRepo(npmLatest: plain)?.repo == "owner/name")
        #expect(ReleaseNotesParser.githubRepo(npmLatest: Data(#"{"name":"x"}"#.utf8)) == nil)
    }

    @Test func githubReleasesSkipDraftsAndPrereleases() {
        let json = """
        [{"tag_name":"v2.0.0","name":"v2.0.0","body":"- big","draft":false,"prerelease":false,"published_at":"2026-10-01T10:00:00Z","html_url":"https://x/2"},
         {"tag_name":"v2.1.0-rc1","name":"rc","body":"rc","draft":false,"prerelease":true},
         {"tag_name":"v2.2.0","name":"wip","body":"draft","draft":true,"prerelease":false},
         {"tag_name":"v1.9.0","name":"Nice release","body":"- small","draft":false,"prerelease":false}]
        """
        let notes = ReleaseNotesParser.githubReleases(Data(json.utf8))
        #expect(notes.map(\.version) == ["2.0.0", "1.9.0"])
        #expect(notes[0].title == nil)
        #expect(notes[1].title == "Nice release")
        #expect(notes[0].publishedAt != nil)
    }

    @Test func changelogSections() {
        let text = """
        # Changelog

        ## [1.3.0] - 2026-02-01
        - Added thing

        ## 1.2.0
        - Fixed thing
        """
        let notes = ReleaseNotesParser.changelog(text)
        #expect(notes.map(\.version) == ["1.3.0", "1.2.0"])
        #expect(notes[0].body.contains("Added thing"))
        #expect(!notes[0].body.contains("Fixed"))
    }

    @Test func agyChangelogList() {
        let text = "1.4.10:\n· Faster start\n· Fix crash\n\n1.4.9:\n· Small fix\n"
        let notes = ReleaseNotesParser.versionColonList(text)
        #expect(notes.map(\.version) == ["1.4.10", "1.4.9"])
        #expect(notes[0].body.contains("- Faster start"))
    }

    @Test func relevantNotesAreTheOnesAfterInstalled() {
        let all = ["1.0.0", "1.1.0", "1.2.0", "1.3.0", "1.4.0"].map { HarnessReleaseNote(version: $0, body: $0) }
        #expect(ReleaseNotesParser.relevant(all, installed: "1.1.0", latest: "1.3.0").map(\.version) == ["1.3.0", "1.2.0"])
        // Up to date: the latest three.
        #expect(ReleaseNotesParser.relevant(all, installed: "1.4.0", latest: "1.4.0").map(\.version) == ["1.4.0", "1.3.0", "1.2.0"])
    }

    @Test func updaterFetchesOnceThenServesTheCache() async throws {
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()
        let reg = HarnessRegistry(paths: HarnessPaths(supportRoot: tempDir()), searchDirs: [fakeBin(["claude"])])
        await reg.detectVersions()
        reg.setLatestVersion("claude", "1.3.0")
        let up = HarnessUpdater(registry: reg) { url in
            counter.n += 1
            if url.host == "registry.npmjs.org" {
                return Data(#"{"version":"1.3.0","repository":{"url":"git+https://github.com/anthropics/claude-code.git"}}"#.utf8)
            }
            return Data(#"[{"tag_name":"v1.3.0","body":"- new","draft":false,"prerelease":false},{"tag_name":"v1.2.3","body":"- old","draft":false,"prerelease":false}]"#.utf8)
        }
        let first = try await up.releaseNotes(id: "claude")
        #expect(first.source == "GitHub releases")
        #expect(first.notes.map(\.version) == ["1.3.0"])   // installed is 1.2.3
        let calls = counter.n
        _ = try await up.releaseNotes(id: "claude")
        #expect(counter.n == calls)                        // cached, no fetch
        // A second updater reads the cache from disk.
        let again = HarnessUpdater(registry: reg) { _ in throw URLError(.notConnectedToInternet) }
        #expect(try await again.releaseNotes(id: "claude").notes.count == 1)
    }

    @Test func autoUpdateChoiceIsSavedPerHarness() {
        let paths = HarnessPaths(supportRoot: tempDir())
        let dirs = [fakeBin(["claude", "pi"])]
        let reg = HarnessRegistry(paths: paths, searchDirs: dirs)
        #expect(reg.infos().first { $0.id == "claude" }?.autoUpdate == nil)
        reg.setAutoUpdate("claude", true)
        #expect(reg.infos().first { $0.id == "claude" }?.autoUpdate == true)
        #expect(reg.infos().first { $0.id == "pi" }?.autoUpdate == nil)
        let reloaded = HarnessRegistry(paths: paths, searchDirs: dirs)
        #expect(reloaded.infos().first { $0.id == "claude" }?.autoUpdate == true)
        reloaded.setAutoUpdate("claude", false)
        #expect(HarnessRegistry(paths: paths, searchDirs: dirs).infos().first { $0.id == "claude" }?.autoUpdate == nil)
    }
}
