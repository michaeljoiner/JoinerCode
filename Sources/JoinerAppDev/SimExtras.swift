import Foundation

/// Naming for the golden device convention: one prepared simulator (app installed, permissions granted,
/// signed in) is saved as `joiner-golden-<name>`. Each run clones it into a disposable `joiner-run-<name>-<tag>`.
public enum GoldenDevice {
    public static let goldenPrefix = "joiner-golden-"
    public static let runPrefix = "joiner-run-"

    public static func goldenName(_ name: String) -> String { goldenPrefix + sanitize(name) }
    public static func runName(_ name: String, tag: String) -> String { runPrefix + sanitize(name) + "-" + sanitize(tag) }
    public static func isGolden(_ deviceName: String) -> Bool { deviceName.hasPrefix(goldenPrefix) }
    public static func isRunClone(_ deviceName: String) -> Bool { deviceName.hasPrefix(runPrefix) }

    public static func sanitize(_ s: String) -> String {
        let cleaned = s.map { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "_" ? $0 : "-" }
        var out = String(cleaned)
        while out.contains("--") { out = out.replacingOccurrences(of: "--", with: "-") }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return out.isEmpty ? "default" : out
    }
}

extension Simctl {
    /// `simctl clone`. The source must be shut down; the message says so, because the raw simctl error does not.
    public func clone(_ sourceUDID: String, name: String) async throws -> String {
        let all = try await list().devices
        guard let src = all.first(where: { $0.udid == sourceUDID }) else {
            throw AppDevError.invalid("No simulator with udid \(sourceUDID). Use sim_list to find one.")
        }
        guard !src.isBooted else {
            throw AppDevError.invalid("Simulator \"\(src.name)\" (\(sourceUDID)) is booted. simctl clone needs the source shut down: call sim_shutdown first, then sim_clone.")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AppDevError.invalid("name must not be empty") }
        let r = try await run(["clone", sourceUDID, trimmed], timeout: 300)
        let udid = r.out.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        guard !udid.isEmpty else { throw AppDevError.parse("simctl clone printed no udid") }
        return udid
    }

    /// `simctl erase` with a clear error when the device is booted (simctl refuses and says only "current state: Booted").
    public func eraseChecked(_ udid: String) async throws {
        if let d = try await list().devices.first(where: { $0.udid == udid }), d.isBooted {
            throw AppDevError.invalid("Simulator \"\(d.name)\" (\(udid)) is booted. Shut it down with sim_shutdown before erasing it.")
        }
        try await erase(udid)
    }
}
