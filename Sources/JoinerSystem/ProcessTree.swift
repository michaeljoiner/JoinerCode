import Darwin
import Foundation

/// Stops a job's process and everything under it, for the owner's Stop in the build queue.
enum ProcessTree {
    /// Every live pid with its parent.
    static func parents() -> [Int32: Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }
        var buffer = [Int32](repeating: 0, count: Int(count) + 128)
        let got = proc_listallpids(&buffer, Int32(buffer.count * MemoryLayout<Int32>.size))
        guard got > 0 else { return [:] }
        var map: [Int32: Int32] = [:]
        for pid in buffer where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size { map[pid] = Int32(bitPattern: info.pbi_ppid) }
        }
        return map
    }

    /// `root` and its descendants, children before parents, so nothing respawns a child mid-way.
    static func tree(of root: Int32, parents: [Int32: Int32]) -> [Int32] {
        var children: [Int32: [Int32]] = [:]
        for (pid, ppid) in parents { children[ppid, default: []].append(pid) }
        var out: [Int32] = [], stack = [root], seen: Set<Int32> = []
        while let p = stack.popLast() {
            guard seen.insert(p).inserted else { continue }
            out.append(p)
            stack.append(contentsOf: children[p] ?? [])
        }
        return out.reversed()
    }

    /// Sends SIGTERM to each root's tree, then SIGKILL to whatever is left after `grace`. Pids in
    /// `protect` (the agents themselves, this daemon) and their ancestors are never signalled: a job pid
    /// that somehow pointed at an agent stops nothing. Returns how many processes were signalled.
    @discardableResult
    static func terminate(_ roots: [Int32], protect: Set<Int32>, grace: Duration = .seconds(3)) async -> Int {
        let map = parents()
        var guarded = protect.union([0, 1, getpid()])
        // Ancestors of a protected pid (its shell, launchd) are off limits too.
        for p in protect {
            var cur = map[p], hops = 0
            while let c = cur, c > 1, hops < 64 { guarded.insert(c); cur = map[c]; hops += 1 }
        }
        let targets = roots.filter { $0 > 1 && !guarded.contains($0) }
            .flatMap { tree(of: $0, parents: map) }
            .filter { !guarded.contains($0) }
        let unique = Array(NSOrderedSet(array: targets)) as? [Int32] ?? targets
        guard !unique.isEmpty else { return 0 }
        for pid in unique { kill(pid, SIGTERM) }
        try? await Task.sleep(for: grace)
        for pid in unique where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        return unique.count
    }
}
