import Foundation
import JoinerProtocol

// Named leases on shared things that aren't files or simulators: a phone on the desk, a test
// account, a hardware rig. One holder at a time, a first-come queue behind it, and the hand-over
// done by JoinerCode: when the holder releases it (or its session ends) the next in line holds it
// and gets a message saying so. Agents used to do this with a lock script, sleep loops polling a log
// for "phone free", and hand-written messages that never came when the holder's session died.

struct LeaseState {
    struct Holder {
        var session: SessionID
        var since: Date
        var note: String?
        var expectedMinutes: Int?
    }
    var holder: Holder?
    var queue: [Holder] = []
}

extension Daemon {
    static func leaseKey(_ project: ProjectID, _ name: String) -> String { project + "|" + name.lowercased() }

    func leaseName(_ raw: String?) -> String? {
        guard let n = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !n.isEmpty, n.count <= 60 else { return nil }
        return n
    }

    /// "kernel for 12 min (power test, about 20 min)"
    func describe(_ h: LeaseState.Holder) -> String {
        let who = sessions[h.session]?.title ?? "an agent"
        let mins = max(0, Int(Date().timeIntervalSince(h.since) / 60))
        var extra: [String] = []
        if let note = h.note, !note.isEmpty { extra.append(note) }
        if let e = h.expectedMinutes { extra.append("expects about \(e) min") }
        return "\(who) for \(mins) min" + (extra.isEmpty ? "" : " (\(extra.joined(separator: ", ")))")
    }

    func leaseAcquire(project: ProjectID, session: Session, name: String, note: String?, expectedMinutes: Int?) -> String {
        let key = Self.leaseKey(project, name)
        var st = coord.extras.leases[key] ?? LeaseState()
        let me = LeaseState.Holder(session: session.id, since: .now, note: note, expectedMinutes: expectedMinutes)
        // A holder whose session is gone (record deleted, or ended for good) holds nothing.
        if let h = st.holder, !holderIsGone(h.session), h.session != session.id {
            if let i = st.queue.firstIndex(where: { $0.session == session.id }) {
                return "Still queued for \"\(name)\" (position \(i + 1)); held by \(describe(h)). You'll get a message the moment it's yours."
            }
            st.queue.append(me)
            coord.extras.leases[key] = st
            return "\"\(name)\" is held by \(describe(h)). You're queued (position \(st.queue.count)). Don't poll: you'll get a message the moment it's yours."
        }
        if var mine = st.holder, mine.session == session.id {
            if let note { mine.note = note }
            if let expectedMinutes { mine.expectedMinutes = expectedMinutes }
            st.holder = mine
            coord.extras.leases[key] = st
            return "You already hold \"\(name)\"."
        }
        st.holder = me
        st.queue.removeAll { $0.session == session.id }
        coord.extras.leases[key] = st
        log("lease \(name) in \(project.prefix(8)) taken by \(session.title)")
        return "You hold \"\(name)\". Call lease_release when you're done; the next agent in line gets it then."
    }

    @discardableResult
    func leaseRelease(project: ProjectID, session: SessionID, name: String, reason: String) -> String {
        let key = Self.leaseKey(project, name)
        guard var st = coord.extras.leases[key] else { return "Nobody holds \"\(name)\"." }
        if st.holder?.session != session {
            let before = st.queue.count
            st.queue.removeAll { $0.session == session }
            coord.extras.leases[key] = st
            return st.queue.count < before ? "Left the queue for \"\(name)\"." : "You don't hold \"\(name)\"."
        }
        let from = sessions[session]?.title ?? "an agent"
        st.holder = nil
        // The next waiter whose session is still running takes it.
        while !st.queue.isEmpty {
            var next = st.queue.removeFirst()
            guard let s = sessions[next.session], s.state != .exited else { continue }
            next.since = .now
            st.holder = next
            deliverMessage("You now hold the \"\(name)\" lease (\(from) \(reason)). Call lease_release when you're done with it.",
                           to: s.id, fromPeer: nil)
            log("lease \(name) passed from \(from) to \(s.title)")
            break
        }
        coord.extras.leases[key] = st.holder == nil && st.queue.isEmpty ? nil : st
        return st.holder.map { "Released \"\(name)\"; \(sessions[$0.session]?.title ?? "the next agent") holds it now." }
            ?? "Released \"\(name)\". Nobody was waiting."
    }

    /// Every lease the session holds or waits for goes to the next in line when it ends.
    func releaseLeases(of s: Session) {
        for (key, st) in coord.extras.leases where key.hasPrefix(s.projectID + "|") {
            let name = String(key.dropFirst(s.projectID.count + 1))
            if st.holder?.session == s.id || st.queue.contains(where: { $0.session == s.id }) {
                leaseRelease(project: s.projectID, session: s.id, name: name, reason: "ended its session")
            }
        }
    }

    /// One line per lease in the project, for lease_list and peers_list.
    func leaseLines(project: ProjectID) -> [String] {
        coord.extras.leases.filter { $0.key.hasPrefix(project + "|") }.sorted { $0.key < $1.key }.compactMap { key, st in
            guard let h = st.holder else { return nil }
            let name = String(key.dropFirst(project.count + 1))
            let waiting = st.queue.compactMap { sessions[$0.session]?.title }
            return "\(name): held by \(describe(h))" + (waiting.isEmpty ? "" : "; waiting: " + waiting.joined(separator: ", "))
        }
    }

    /// Leases the session holds, for its peers_list line.
    func leasesHeld(by sid: SessionID, project: ProjectID) -> [String] {
        coord.extras.leases.filter { $0.key.hasPrefix(project + "|") && $0.value.holder?.session == sid }
            .map { String($0.key.dropFirst(project.count + 1)) }.sorted()
    }
}
