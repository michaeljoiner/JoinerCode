import Foundation

/// Chooses the account for a new agent when none was named. Shared by the daemon (which decides) and
/// the clients (which show the choice before launching).
///
/// Accounts above `usageCeiling` of their 5 hour or weekly window are skipped. The project's default
/// account wins while it is under the ceiling; otherwise the account with the most room left does.
/// When every account is over, the one with the most room left is used anyway and `note` says so.
public enum AccountPicker {
    public static let usageCeiling = 0.85

    public struct Pick: Sendable, Equatable {
        public var account: Account?
        /// Set when the pick is not the obvious one: the default was over the ceiling, or every account is.
        public var note: String?
        public init(account: Account?, note: String? = nil) { self.account = account; self.note = note }
    }

    /// Used fraction of the fuller of the two windows. A window whose reset time has passed counts as
    /// empty; an unknown fraction counts as 0.
    public static func usedFraction(_ a: Account, now: Date = .now) -> Double {
        func used(_ u: UsageSnapshot?) -> Double {
            guard let u, let f = u.fraction else { return 0 }
            if let reset = u.resetsAt, reset <= now { return 0 }
            return min(max(f, 0), 1)
        }
        return max(used(a.usage), used(a.weeklyUsage))
    }

    public static func isOverCeiling(_ a: Account, now: Date = .now) -> Bool {
        usedFraction(a, now: now) > usageCeiling
    }

    /// - Parameters:
    ///   - harnessName: shown in the note ("Claude Code"); nil uses the harness id.
    ///   - preferred: the project's default account for this harness.
    public static func pick(_ accounts: [Account], harnessID: HarnessID, harnessName: String? = nil,
                            preferred: AccountID? = nil, now: Date = .now) -> Pick {
        let harnessID = HarnessRetirement.current(harnessID)
        let candidates = accounts.filter { HarnessRetirement.current($0.harnessID) == harnessID && $0.isAllowed(for: harnessID) }
            .sorted { $0.label == $1.label ? $0.id < $1.id : $0.label < $1.label }
        guard !candidates.isEmpty else { return Pick(account: nil) }
        let used = Dictionary(candidates.map { ($0.id, usedFraction($0, now: now)) }) { a, _ in a }
        func roomier(_ a: Account, _ b: Account) -> Bool { (used[a.id] ?? 0) < (used[b.id] ?? 0) }

        let preferredAccount = preferred.flatMap { id in candidates.first { $0.id == id } }
        if let p = preferredAccount, (used[p.id] ?? 0) <= usageCeiling { return Pick(account: p) }

        let ceiling = percent(usageCeiling)
        if let best = candidates.filter({ (used[$0.id] ?? 0) <= usageCeiling }).min(by: roomier) {
            let note = preferredAccount.map {
                "\($0.label) is over \(ceiling) of its usage window, so this agent uses \(best.label)."
            }
            return Pick(account: best, note: note)
        }

        // Every account is over the ceiling: use the one with the most room left and say so.
        guard let best = candidates.min(by: roomier) else { return Pick(account: nil) }
        let name = harnessName ?? harnessID
        let detail = "\(percent(used[best.id] ?? 0)) used" + (resetText(best, now: now).map { ", \($0)" } ?? "")
        let note = candidates.count == 1
            ? "\(best.label) is the only \(name) account and it is over \(ceiling) of its usage window (\(detail))."
            : "Every \(name) account is over \(ceiling) of its usage window. Using \(best.label), which has the most left (\(detail))."
        return Pick(account: best, note: note)
    }

    static func percent(_ f: Double) -> String { "\(Int((f * 100).rounded()))%" }

    /// "resets in 2h 10m" for the fuller window, nil when its reset time is unknown.
    static func resetText(_ a: Account, now: Date) -> String? {
        let windows = [a.usage, a.weeklyUsage].compactMap { $0 }.filter { ($0.resetsAt ?? .distantFuture) > now }
        guard let full = windows.max(by: { ($0.fraction ?? 0) < ($1.fraction ?? 0) }),
              let reset = full.resetsAt else { return nil }
        let minutes = max(1, Int(reset.timeIntervalSince(now) / 60))
        if minutes < 60 { return "resets in \(minutes)m" }
        let hours = minutes / 60
        if hours < 48 { return minutes % 60 == 0 ? "resets in \(hours)h" : "resets in \(hours)h \(minutes % 60)m" }
        return "resets in \(hours / 24) days"
    }
}
