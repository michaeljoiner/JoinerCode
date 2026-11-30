import Foundation

// Which simulators run slim (simslim) and which run stock, and what a slim one keeps on.

/// How a simulator's background services are set up.
public enum SimMode: String, Sendable, Codable, Hashable { case slim, stock }

/// A choice of mode: a project's setting or a tool call's `mode` argument.
public enum SimModeChoice: String, Sendable, Codable, Hashable, CaseIterable {
    case auto, slim, stock
}

/// What the simulator is booted for.
public enum SimPurpose: Sendable, Hashable {
    /// Agents' own work: sim_boot, tests, runs, Xcode device sessions.
    case agent
    /// App Store screenshots and previews: wallpaper, widgets and posters must render.
    case storeMedia
}

/// The mode a simulator should run in, the categories a slim one keeps on, and why.
public struct SimPlan: Sendable, Hashable {
    public var mode: SimMode
    public var keep: [String]
    public var reason: String
    public init(mode: SimMode, keep: [String] = [], reason: String) { self.mode = mode; self.keep = keep; self.reason = reason }
}

/// A simulator's current setup as simslim reports it.
public struct SimSetup: Sendable, Hashable {
    public var mode: SimMode
    /// Categories fully on (all of them when stock).
    public var kept: [String]
    public init(mode: SimMode, kept: [String]) { self.mode = mode; self.kept = kept }
}

/// What to do to a simulator so it matches a plan.
public enum SimTransition: Sendable, Hashable {
    case none
    /// Shut down: write the slim overrides so the next boot comes up slim (no boot now).
    case prepareSlim(except: [String])
    /// Shut down: clear the overrides so the next boot comes up stock.
    case prepareStock
    /// Booted and slim: turn these categories on in the running session (no reboot).
    case enableLive([String])
    /// Booted and stock: stop the services in the running session (no reboot).
    case slimLive(except: [String])
    /// Booted and slim, stock wanted: back to stock, which reboots it.
    case rebootStock
}

public enum SimModePolicy {
    /// In Auto, a slim simulator that would keep so many categories that less than this share of the
    /// saving is left runs stock instead.
    public static let minSavingShare = 0.5

    /// - Parameters:
    ///   - call: the tool call's `mode` argument, if any.
    ///   - keep: the call's `keep` argument (categories or feature ids).
    ///   - project: the project's setting.
    ///   - needs: the project's needs (feature ids such as push, storekit), derived plus edits.
    ///   - catalog: simslim's catalog, or nil when simslim is missing or failed.
    public static func plan(call: SimModeChoice?, keep: [String], project: SimModeChoice, needs: [String],
                            purpose: SimPurpose, catalog: SimSlimCatalog?) -> SimPlan {
        guard let catalog else { return SimPlan(mode: .stock, reason: "simslim is not available") }
        if purpose == .storeMedia {
            return SimPlan(mode: .stock, reason: "App Store media needs wallpaper and widgets")
        }
        let choice = call ?? project
        if choice == .stock {
            return SimPlan(mode: .stock, reason: call == .stock ? "stock was asked for" : "the project is set to always stock")
        }
        let kept = catalog.categories(for: needs + keep)
        if choice == .slim {
            return SimPlan(mode: .slim, keep: kept, reason: call == .slim ? "slim was asked for" : "the project is set to always slim")
        }
        let full = catalog.savingMB(keeping: [])
        let left = catalog.savingMB(keeping: Set(kept))
        if full > 0, Double(left) / Double(full) < minSavingShare {
            return SimPlan(mode: .stock, keep: kept, reason: "the app needs " + kept.joined(separator: ", ") + ", which leaves little to save")
        }
        return SimPlan(mode: .slim, keep: kept, reason: kept.isEmpty ? "slim by default" : "slim, keeping what the app needs")
    }

    /// The step that brings a simulator to `plan`. Switching a booted simulator costs a reboot, so a slim
    /// one that needs more gets those categories turned on live, and a booted stock one is slimmed live
    /// only when slim was asked for (`explicit`); only a full switch to stock reboots.
    public static func transition(to plan: SimPlan, from current: SimSetup?, booted: Bool, explicit: Bool) -> SimTransition {
        guard booted else {
            switch plan.mode {
            case .slim: return .prepareSlim(except: plan.keep)
            case .stock: return current?.mode == .stock ? .none : .prepareStock
            }
        }
        guard let current else { return .none }   // unknown state: leave a booted simulator alone
        switch (current.mode, plan.mode) {
        case (.stock, .stock): return .none
        case (.slim, .slim):
            let missing = plan.keep.filter { !current.kept.contains($0) }
            return missing.isEmpty ? .none : .enableLive(missing)
        case (.stock, .slim): return explicit ? .slimLive(except: plan.keep) : .none
        case (.slim, .stock):
            if explicit { return .rebootStock }
            // Auto chose stock for what the app needs: turn that on live rather than reboot.
            let missing = plan.keep.filter { !current.kept.contains($0) }
            return missing.isEmpty ? .none : .enableLive(missing)
        }
    }
}
