import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

struct GlobTests {
    @Test func doubleStar() {
        #expect(Glob.matches("Timer/**", "Timer/a/b.swift"))
        #expect(Glob.matches("Timer/**", "Timer/a.swift"))
        #expect(!Glob.matches("Timer/**", "Other/a.swift"))
        #expect(Glob.matches("**/*.swift", "a/b/c.swift"))
        #expect(Glob.matches("**/*.swift", "c.swift"))
        #expect(Glob.matches("a/**/z", "a/z"))
        #expect(Glob.matches("a/**/z", "a/b/c/z"))
        #expect(!Glob.matches("a/**/z", "a/b/c/y"))
    }
    @Test func singleStarStaysInSegment() {
        #expect(Glob.matches("Sources/*.swift", "Sources/a.swift"))
        #expect(!Glob.matches("Sources/*.swift", "Sources/x/a.swift"))
        #expect(Glob.matches("*", "README.md"))
        #expect(!Glob.matches("*", "dir/README.md"))
    }
    @Test func questionMark() {
        #expect(Glob.matches("a?c", "abc"))
        #expect(!Glob.matches("a?c", "a/c"))
        #expect(!Glob.matches("a?c", "ac"))
    }
    @Test func directoryPatterns() {
        #expect(Glob.directoryPattern(forRelativePath: "Timer/Views/A.swift") == "Timer/Views/*")
        #expect(!Glob.matches(Glob.directoryPattern(forRelativePath: "port/build.sh"), "port/shell/a.lua"))
        #expect(Glob.directoryPattern(forRelativePath: "Package.swift") == "*")
        #expect(Glob.relativePath("/p/root/Timer/a.swift", root: "/p/root") == "Timer/a.swift")
        #expect(Glob.relativePath("/p/other/a.swift", root: "/p/root") == nil)
    }
}

func failure<T>(_ r: Result<T, TaskFailure>) -> TaskFailure? {
    if case .failure(let f) = r { return f }
    return nil
}

struct BoardRuleTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func numbersIncrementPerProject() {
        var s = CoordinationStore()
        let a = s.createTask(project: "p1", title: "A", body: "", blockedBy: [], createdBy: nil, now: now)
        let b = s.createTask(project: "p1", title: "B", body: "", blockedBy: [], createdBy: nil, now: now)
        let c = s.createTask(project: "p2", title: "C", body: "", blockedBy: [], createdBy: nil, now: now)
        #expect(a.number == 1)
        #expect(b.number == 2)
        #expect(c.number == 1)
        s.tasks[b.id] = nil
        let d = s.createTask(project: "p1", title: "D", body: "", blockedBy: [], createdBy: nil, now: now)
        #expect(d.number == 3)
    }

    @Test func claimFailsWhenBlockedThenSucceeds() throws {
        var s = CoordinationStore()
        let a = s.createTask(project: "p", title: "A", body: "", blockedBy: [], createdBy: nil, now: now)
        let b = s.createTask(project: "p", title: "B", body: "", blockedBy: ["#1"], createdBy: nil, now: now)
        let r1 = s.claimTask("2", project: "p", by: "s1", now: now)
        #expect(failure(r1) == .blocked([1]))
        _ = try s.claimTask("1", project: "p", by: "s1", now: now).get()
        _ = try s.completeTask("1", project: "p", by: "s1", summary: "done", now: now).get()
        #expect(s.tasks[a.id]?.status == .review)
        // Finished work waiting for review no longer holds up what depends on it.
        #expect(s.unblockedTasks(in: "p").map(\.id) == [b.id])
        let got = try s.claimTask(b.id, project: "p", by: "s2", now: now).get()
        #expect(got.assignee == "s2" && got.status == .inProgress)
    }

    @Test func claimFailsWhenTakenAndIsIdempotentForOwner() throws {
        var s = CoordinationStore()
        _ = s.createTask(project: "p", title: "A", body: "", blockedBy: [], createdBy: nil, now: now)
        _ = try s.claimTask("1", project: "p", by: "s1", now: now).get()
        let r3 = s.claimTask("1", project: "p", by: "s2", now: now)
        #expect(failure(r3) == .taken(by: "s1"))
        let again = try? s.claimTask("1", project: "p", by: "s1", now: now).get()
        #expect(again != nil)
        let r4 = s.updateTask("1", project: "p", by: "s2", status: "done", note: nil, now: now)
        #expect(failure(r4) == .notYours)
        let r5 = s.updateTask("1", project: "p", by: "s1", status: "nope", note: nil, now: now)
        #expect(failure(r5) == .badStatus("nope"))
        let r6 = s.claimTask("9", project: "p", by: "s1", now: now)
        #expect(failure(r6) == .notFound("9"))
    }

    @Test func aPeerCanAppendANoteButNotChangeStatus() throws {
        var s = CoordinationStore()
        _ = s.createTask(project: "p", title: "A", body: "", blockedBy: [], createdBy: nil, now: now)
        _ = try s.claimTask("1", project: "p", by: "s1", now: now).get()
        _ = try s.updateTask("1", project: "p", by: "s1", status: nil, note: "mine", now: now).get()
        let noted = try s.updateTask("1", project: "p", by: "s2", status: nil, note: "kernel saw a crash", now: now, peerTitle: "kernel").get()
        #expect(noted.note == "mine\n[kernel] kernel saw a crash")
        #expect(noted.status == .inProgress && noted.assignee == "s1")
        // Status, with or without a note, stays with the assignee.
        #expect(failure(s.updateTask("1", project: "p", by: "s2", status: "review", note: "x", now: now)) == .notYours)
        #expect(failure(s.updateTask("1", project: "p", by: "s2", status: nil, note: "  ", now: now)) == .notYours)
        // task_complete from a peer keeps the summary as a note and leaves the status.
        let kept = try s.completeTask("1", project: "p", by: "s3", summary: "done on my side", now: now, peerTitle: "media").get()
        #expect(kept.status == .inProgress && kept.note?.hasSuffix("[media] done on my side") == true)
        // The coordinator can finish it.
        let done = try s.completeTask("1", project: "p", by: "coord", summary: "ok", now: now, manager: true).get()
        #expect(done.status == .review)
    }
}

struct ClaimTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let live: (SessionID) -> String? = { _ in "/root" }

    @Test func conflictNamesOwnerAndIgnoresSelfAndExpired() {
        var s = CoordinationStore()
        _ = s.addClaims(project: "p", session: "a", patterns: ["Timer/**"], ttl: 900, now: now, workRoot: live, root: "/root")
        #expect(s.conflict(relativePath: "Timer/x.swift", root: "/root", session: "b", project: "p", now: now, workRoot: live)?.sessionID == "a")
        #expect(s.conflict(relativePath: "Timer/x.swift", root: "/root", session: "a", project: "p", now: now, workRoot: live) == nil)
        #expect(s.conflict(relativePath: "Other/x.swift", root: "/root", session: "b", project: "p", now: now, workRoot: live) == nil)
        #expect(s.conflict(relativePath: "Timer/x.swift", root: "/root", session: "b", project: "p",
                           now: now.addingTimeInterval(901), workRoot: live) == nil)
    }

    @Test func claimsInOtherCheckoutsDoNotConflict() {
        var s = CoordinationStore()
        _ = s.addClaims(project: "p", session: "a", patterns: ["**"], ttl: 900, now: now, workRoot: { _ in "/wt1" }, root: "/wt1")
        #expect(s.conflict(relativePath: "x", root: "/wt2", session: "b", project: "p", now: now, workRoot: { $0 == "a" ? "/wt1" : "/wt2" }) == nil)
        // A dead owner holds nothing.
        #expect(s.conflict(relativePath: "x", root: "/wt1", session: "b", project: "p", now: now, workRoot: { _ in nil }) == nil)
    }

    @Test func renewReleaseAndExpiry() {
        var s = CoordinationStore()
        _ = s.addClaims(project: "p", session: "a", patterns: ["A/**"], ttl: 900, now: now, workRoot: live, root: "/root")
        let later = now.addingTimeInterval(600)
        let r = s.addClaims(project: "p", session: "a", patterns: ["A/**"], ttl: 900, now: later, workRoot: live, root: "/root")
        #expect(s.claims.count == 1)
        #expect(r.held.first?.expiresAt == later.addingTimeInterval(900))
        #expect(s.nextDeadline() == later.addingTimeInterval(900))
        let early = s.pruneExpiredClaims(now: later.addingTimeInterval(899))
        let onTime = s.pruneExpiredClaims(now: later.addingTimeInterval(900))
        #expect(!early && onTime)
        _ = s.addClaims(project: "p", session: "a", patterns: ["A/**", "B/"], ttl: 900, now: now, workRoot: live, root: "/root")
        #expect(s.claims.values.map(\.pattern).sorted() == ["A/**", "B/**"])
        let r1 = s.release(session: "a", patterns: ["B/"])
        #expect(r1)
        #expect(s.claims.count == 1)
        let r2 = s.release(session: "a", patterns: nil)
        #expect(r2)
        #expect(s.claims.isEmpty)
    }

    @Test func overlapIsReported() {
        var s = CoordinationStore()
        _ = s.addClaims(project: "p", session: "a", patterns: ["Timer/**"], ttl: 900, now: now, workRoot: live, root: "/root")
        let r = s.addClaims(project: "p", session: "b", patterns: ["Timer/Views/**"], ttl: 900, now: now, workRoot: live, root: "/root")
        #expect(r.overlaps.map(\.sessionID) == ["a"])
    }
}

struct ProposalTests {
    @Test func effectsPerKind() {
        let idea = Proposal(projectID: "p", kind: .idea, title: "t", tasks: ["x", "y"],
                            spawn: [SpawnRequest(harnessID: "claude", title: "w", prompt: "go")])
        #expect(CoordinationStore.approvalEffects(idea) == [.createTasks(["x", "y"]), .spawn(idea.spawn)])
        #expect(CoordinationStore.approvalEffects(Proposal(projectID: "p", kind: .idea, title: "t")) == [.markOnly])
        #expect(CoordinationStore.approvalEffects(Proposal(projectID: "p", kind: .ship, title: "t")) == [.ship])
        #expect(CoordinationStore.approvalEffects(Proposal(projectID: "p", kind: .notice, title: "t")) == [.markOnly])
        let edit = Proposal(projectID: "p", kind: .instructionEdit, title: "t", path: "CLAUDE.md", diff: "d")
        #expect(CoordinationStore.approvalEffects(edit) == [.applyDiff(path: "CLAUDE.md", diff: "d")])
        #expect(CoordinationStore.approvalEffects(Proposal(projectID: "p", kind: .instructionEdit, title: "t")) == [.markOnly])
    }

    @Test func spawnsLinkToCreatedTasksOneToOne() {
        let t1 = BoardTask(projectID: "p", number: 1, title: "a"), t2 = BoardTask(projectID: "p", number: 2, title: "b")
        let spawns = [SpawnRequest(harnessID: "claude", title: "w1", prompt: ""), SpawnRequest(harnessID: "claude", title: "w2", prompt: "", taskID: "keep")]
        let linked = CoordinationStore.linkSpawns(spawns, to: [t1, t2])
        #expect(linked.map(\.taskID) == [t1.id, "keep"])
        #expect(CoordinationStore.linkSpawns(spawns, to: [t1]).map(\.taskID) == [nil, "keep"])
    }

    @Test func resolvedProposalsExpireAfterSevenDays() {
        var s = CoordinationStore()
        let t0 = Date(timeIntervalSince1970: 0)
        let p = Proposal(projectID: "p", kind: .notice, title: "n", state: .approved)
        s.proposals[p.id] = p
        s.resolvedAt[p.id] = t0
        #expect(s.nextDeadline() == t0.addingTimeInterval(7 * 86400))
        let early = s.pruneResolvedProposals(now: t0.addingTimeInterval(7 * 86400 - 1))
        let due = s.pruneResolvedProposals(now: t0.addingTimeInterval(7 * 86400))
        #expect(early.isEmpty)
        #expect(due == [p.id])
        #expect(s.proposals.isEmpty)
    }

    @Test func resolvedProposalsLoseTheirPayloadAfterADay() {
        var s = CoordinationStore()
        let t0 = Date(timeIntervalSince1970: 0)
        let p = Proposal(projectID: "p", kind: .idea, title: "Big idea", body: String(repeating: "x", count: 5000),
                         tasks: ["a"], spawn: [SpawnRequest(harnessID: "claude", title: "w", prompt: "long prompt")], state: .approved)
        let open = Proposal(projectID: "p", kind: .idea, title: "Open", body: "keep")
        s.proposals[p.id] = p; s.proposals[open.id] = open
        s.resolvedAt[p.id] = t0
        #expect(s.nextDeadline() == t0.addingTimeInterval(86400))
        #expect(s.stripResolvedProposals(now: t0.addingTimeInterval(86400 - 1)).isEmpty)
        let stripped = s.stripResolvedProposals(now: t0.addingTimeInterval(86400))
        #expect(stripped.count == 1)
        let q = s.proposals[p.id]
        #expect(q?.title == "Big idea" && q?.state == .approved && q?.body == "" && q?.spawn.isEmpty == true && q?.tasks.isEmpty == true)
        #expect(s.proposals[open.id]?.body == "keep")
        // Done once: the next deadline is the 7 day removal, and a second pass changes nothing.
        #expect(s.nextDeadline() == t0.addingTimeInterval(7 * 86400))
        #expect(s.stripResolvedProposals(now: t0.addingTimeInterval(2 * 86400)).isEmpty)
    }

    @Test func persistedRoundTripAndOldFilesLoad() throws {
        var s = CoordinationStore()
        _ = s.createTask(project: "p", title: "A", body: "", blockedBy: [], createdBy: nil, now: .now)
        s.autoApprove.insert("p")
        let data = try JoinerWire.encoder.encode(s.persisted)
        let back = CoordinationStore(try JoinerWire.decoder.decode(CoordinationPersisted.self, from: data))
        #expect(back.tasks.count == 1 && back.autoApprove == ["p"] && back.taskCounters["p"] == 1)
        let old = #"{"projects":[],"accounts":[],"sessions":[],"policy":{"maxBootedDevices":2,"maxConcurrentHeavyJobs":1,"holdAtMemoryUsedFraction":0.85,"minFreeDiskBytes":1}}"#
        let st = try JoinerWire.decoder.decode(PersistedState.self, from: Data(old.utf8))
        #expect(st.coordination == nil)
    }
}

struct BashGuardTests {
    @Test(arguments: [
        "git commit -m x", "git push origin main", "git -C /x checkout main", "git reset --hard", "git branch -D foo",
        "git branch newbranch", "rm -rf build", "mv a b", "echo hi > out.txt", "cat a >> b", "ls | tee out", "sed -i '' s/a/b/ f",
        "sed -i.bak s/a/b/ f", "npm install left-pad", "pip install x", "brew install jq", "cd x && rm y", "sudo rm -rf /",
        "bash -c 'rm -rf x'", "echo $(rm x)", "FOO=1 git add .", "xargs rm", "touch f", "cp a b",
        // Not on the read-only allowlist: builds, tests and unknown commands are a worker's job.
        "swift build 2>&1 | tail", "npm test", "cmd 2>&1",
        // Only 2>&1 and 2>/dev/null are accepted redirections.
        "echo hi > /dev/null",
    ])
    func denies(_ cmd: String) { #expect(BashWriteGuard.denyReason(cmd) != nil, "\(cmd)") }

    @Test(arguments: [
        "git status", "git log --oneline -5", "git diff HEAD~1", "git branch", "git branch --show-current", "ls -la",
        "cat README.md", "grep -rn \"a > b\" Sources", "ls 2>/dev/null",
        "rg 'foo' | head", "find . -name '*.swift'", "echo \"rm -rf\"", "sed -n 1,5p f",
    ])
    func allows(_ cmd: String) { #expect(BashWriteGuard.denyReason(cmd) == nil, "\(cmd)") }
}

struct DigestTests {
    @Test func finishedTurnsAloneWaitForSomethingToActOn() {
        var d = DigestCoalescer()
        let t0 = Date(timeIntervalSince1970: 1000)
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, nil)), now: t0)
        _ = d.add(DigestEvent(key: "merged:a", title: "A", kind: .merged(3)), now: t0.addingTimeInterval(5))
        #expect(d.quietUntil(now: t0.addingTimeInterval(60)) == t0.addingTimeInterval(DigestCoalescer.quietHold))
        #expect(d.quietUntil(now: t0.addingTimeInterval(DigestCoalescer.quietHold + 1)) == nil)
        // Anything to decide ends the hold.
        _ = d.add(DigestEvent(key: "state:b", title: "B", kind: .state(.needsInput, "which?")), now: t0.addingTimeInterval(70))
        #expect(d.quietUntil(now: t0.addingTimeInterval(80)) == nil)
        #expect(d.drain()?.contains("- A finished its turn") == true)
        #expect(d.quietUntil(now: t0.addingTimeInterval(90)) == nil)
    }

    @Test func firstEventStartsTimerAndLaterOnesCoalesce() {
        var d = DigestCoalescer()
        let e1 = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.needsInput, "ok?")))
        let e2 = d.add(DigestEvent(key: "state:b", title: "B", kind: .state(.done, nil)))
        // The same agent reporting again replaces its earlier line.
        let e3 = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, "all green")))
        let e4 = d.add(DigestEvent(key: "task:1", title: "B", kind: .taskCompleted("Fix")))
        #expect(e1 && !e2 && !e3 && !e4)
        let text = d.drain() ?? ""
        #expect(text.contains("- A finished its turn: all green"))
        #expect(!text.contains("waiting for input"))
        #expect(text.contains("- B finished its turn"))
        #expect(text.contains("completed task \"Fix\""))
        #expect(text.split(separator: "\n").count == 5)
        #expect(d.drain() == nil)
        let e5 = d.add(DigestEvent(key: "pr:a", title: "A", kind: .checksFailed(["build"])))
        #expect(e5)
    }

    @Test func repeatedLinesAreDroppedAndQuietDigestsSkipTheNudge() {
        var d = DigestCoalescer()
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, "all green")))
        let first = d.drain() ?? ""
        #expect(first.contains("- A finished its turn: all green"))
        // A finished turn alone doesn't ask the coordinator to go check the board.
        #expect(!first.contains("peers_list"))
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.done, "all green")))
        #expect(d.drain() == nil)
        _ = d.add(DigestEvent(key: "state:a", title: "A", kind: .state(.needsInput, "which one?")))
        #expect(d.drain()?.contains("peers_list") == true)
    }
}
