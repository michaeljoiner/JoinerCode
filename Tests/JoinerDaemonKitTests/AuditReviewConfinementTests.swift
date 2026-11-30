import Foundation
import Darwin
import Testing
@testable import JoinerDaemonKit

// Security review (Nov 10): file preview confinement, and coordinator shell inputs that got past
// the old BashWriteGuard (each must now be refused).

@Suite struct AuditReviewPreviewTests {
    private func makeDir() throws -> (URL, () -> Void) {
        let base = FileManager.default.temporaryDirectory.appending(path: "auditrv\(UInt32.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: base.appending(path: "session"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appending(path: "away"), withIntermediateDirectories: true)
        return (base, { try? FileManager.default.removeItem(at: base) })
    }

    private func resolved(_ u: URL) -> String { u.standardizedFileURL.resolvingSymlinksInPath().path }

    /// A FIFO named like a text file used to block the preview queue forever in `Data(contentsOf:)`.
    @Test func fifoIsRefusedWithoutBlocking() throws {
        let (base, cleanup) = try makeDir()
        defer { cleanup() }
        let fifo = base.appending(path: "session/pipe.txt")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        let roots = [resolved(base.appending(path: "session"))]
        DispatchQueue.global().async {
            box.ok = (try? Daemon.buildPreview(fifo.path, base: base.path, roots: roots).get()) != nil
            done.signal()
        }
        let finished = done.wait(timeout: .now() + 3) == .success
        if !finished {
            // Unblock the stuck read so the test process can go on.
            let w = Darwin.open(fifo.path, O_WRONLY | O_NONBLOCK)
            if w >= 0 { Darwin.close(w) }
            _ = done.wait(timeout: .now() + 3)
        }
        #expect(finished, "the read blocked on a FIFO")
        #expect(!box.ok)
    }

    /// The check runs on the descriptor actually opened: a link swapped in after `previewAllowed`
    /// passed (the race this simulates) can't redirect the read outside the roots.
    @Test func readIsRecheckedOnTheOpenedFile() throws {
        let (base, cleanup) = try makeDir()
        defer { cleanup() }
        try Data("secret".utf8).write(to: base.appending(path: "away/notes.txt"))
        let link = base.appending(path: "session/notes.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base.appending(path: "away/notes.txt"))
        let roots = [resolved(base.appending(path: "session"))]
        #expect(Daemon.readConfined(link, roots: roots, cap: 100) == nil)
        try FileManager.default.removeItem(at: link)
        try Data("mine".utf8).write(to: link)
        #expect(Daemon.readConfined(link, roots: roots, cap: 100).map { String(decoding: $0.data, as: UTF8.self) } == "mine")
        #expect(Daemon.readConfined(link, roots: roots, cap: 2).map { ($0.data.count, $0.total) }.map { $0 == (2, 4) } == true)
    }

    /// The image inliner used to read a whole file before comparing it to the budget.
    @Test func inlinerSkipsOversizedPicturesWithoutReadingThem() throws {
        let (base, cleanup) = try makeDir()
        defer { cleanup() }
        let dir = base.appending(path: "session")
        let fd = Darwin.open(dir.appending(path: "huge.png").path, O_WRONLY | O_CREAT, 0o600)
        #expect(fd >= 0 && ftruncate(fd, off_t(Daemon.previewDataCap) * 4) == 0)
        Darwin.close(fd)
        let out = Daemon.inlineLocalImages(#"<img src="huge.png">"#, folder: dir, roots: [resolved(dir)])
        #expect(out == #"<img src="huge.png">"#)
    }

    /// Only this user's own temporary folder, not every cache under /var/folders.
    @Test func tempRootsAreTheUsersOwnTemporaryFolder() {
        let own = resolved(URL(fileURLWithPath: NSTemporaryDirectory()))
        #expect(Daemon.previewTempRoots.contains(own))
        #expect(!Daemon.previewTempRoots.contains("/var/folders") && !Daemon.previewTempRoots.contains("/private/var/folders"))
        let cache = URL(fileURLWithPath: own).deletingLastPathComponent().appending(path: "C/com.example/state.json")
        #expect(!Daemon.previewAllowed(cache, roots: Daemon.previewRoots([])))
    }

    private final class Box: @unchecked Sendable { var ok = false }
}

/// Each line runs a write or another program in bash and zsh (checked by hand in a scratch folder),
/// and the old BashWriteGuard called it read-only. The fail-closed guard refuses every one.
@Test func bashWriteGuardBypasses() {
    let bypasses = [
        "echo #'\ntouch /tmp/pwn #'",                                  // a quote inside a comment
        "echo $'\\' ; echo ' ; touch /tmp/pwn #'",                    // ANSI-C \' closes later than the guard thinks
        "echo x\r\ntouch /tmp/pwn",                                    // CR LF is one Swift Character, not a newline
        "echo 'x'\u{301}\ntouch /tmp/pwn #'",                          // a combining mark glued to the closing quote
        "env '-S touch /tmp/pwn'",                                     // wrapper options are skipped, then nothing is left
        "printf '%s\\0' touch /tmp/pwn | xargs -0 env",                // xargs takes the program from stdin
        "find . -maxdepth 0 $'-exec' touch /tmp/pwn \\;",              // $'..' hides an option from the flag checks
        "printf -v X -- -delete; find /tmp/dir $X",                    // option carried in a variable
        "echo data 1<>/tmp/pwn",                                       // <> opens read-write and creates
        "sort --o=/tmp/pwn /etc/hosts",                                // abbreviated --output
        "env time -o/tmp/pwn ls",                                      // time -o writes its report
        "git grep --open='touch /tmp/pwn #' x",                        // abbreviated --open-files-in-pager runs a program
        "git branch --unset-up",                                       // abbreviated --unset-upstream rewrites .git/config
        "./node_modules/.bin/git log",                                 // any program named like a reader
        "fd -Hx touch /tmp/pwn",                                       // fd runs a program per match
        "rg --hostname-bin=/tmp/pwn x",                                // rg runs this to find the host name
    ]
    for cmd in bypasses {
        #expect(BashWriteGuard.denyReason(cmd) != nil, "\(cmd.debugDescription)")
    }
}
