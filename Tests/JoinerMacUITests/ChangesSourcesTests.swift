import Testing
import Foundation
import JoinerProtocol
@testable import JoinerMacUI

@Suite struct ChangesSourcesTests {
    private let diff = """
    diff --git a/a.txt b/a.txt
    index 111..222 100644
    --- a/a.txt
    +++ b/a.txt
    @@ -1,2 +1,2 @@
     one
    -two
    +TWO
    diff --git a/dir/new file.txt b/dir/new file.txt
    new file mode 100644
    --- /dev/null
    +++ b/dir/new file.txt
    @@ -0,0 +1,2 @@
    +x
    +y
    diff --git a/gone.txt b/gone.txt
    deleted file mode 100644
    --- a/gone.txt
    +++ /dev/null
    @@ -1 +0,0 @@
    -bye
    """

    @Test func splitsFilesWithKindsAndCounts() {
        let s = DiffSplitter.split(diff)
        #expect(s.map(\.change.path) == ["a.txt", "dir/new file.txt", "gone.txt"])
        #expect(s.map(\.change.kind) == [.modified, .added, .deleted])
        #expect(s[0].change.insertions == 1 && s[0].change.deletions == 1)
        #expect(s[1].change.insertions == 2 && s[2].change.deletions == 1)
        #expect(DiffSplitter.split("").isEmpty)
        // A file section parses to commentable lines with new-side numbers.
        let lines = DiffLine.parse(s[0].text)
        #expect(lines.first(where: { $0.kind == .add })?.number == "2")
        #expect(lines.first(where: { $0.kind == .del })?.number == "2")
    }

    @Test func chipLabelAndRewindReason() {
        #expect(ReviewDraft.chipLabel(ReviewComment(path: "Sources/A.swift", line: 12, text: "x")) == "A.swift:12")
        #expect(ReviewDraft.chipLabel(ReviewComment(path: "b/C.swift", line: 3, onOldSide: true, text: "x")) == "C.swift:3 (old)")
        var s = Session(projectID: "p", harnessID: "generic", title: "t", cwd: "/tmp", state: .ready)
        #expect(rewindDisabledReason(for: s)?.contains("conversation") == true)
        s.driverCapabilities = SessionDriverCapabilities(resume: true)
        #expect(rewindDisabledReason(for: s) == nil)
    }
}
