import Foundation

/// Validation for strings that end up in a path or in an `adb shell` command line.
public enum SafeInput {
    private static func matches(_ s: String, _ pattern: String, maxLength: Int = 256) -> Bool {
        !s.isEmpty && s.utf8.count <= maxLength && s.range(of: pattern, options: .regularExpression) != nil
    }

    /// `en`, `en-US`, `zh-Hans-CN`, `pt_BR`. Nothing that could hold a slash or a dot-dot.
    public static func isValidLocale(_ s: String) -> Bool {
        matches(s, #"^[A-Za-z]{2,3}([-_][A-Za-z0-9]{2,8})*$"#, maxLength: 35)
    }
    /// `com.example.app`. No `$`: `adb shell` hands the line to the device shell, which would expand
    /// `com.x$HOME`. Android package names never contain one.
    public static func isValidPackage(_ s: String) -> Bool { matches(s, #"^[A-Za-z0-9._]+$"#) }
    /// `com.example.app/.MainActivity` or a bare class name. No `$` either: callers pass the component
    /// to `am start -n` unquoted, where an inner class `Outer$Inner` would expand to `Outer`. Such an
    /// activity is refused rather than started as the wrong class.
    public static func isValidActivity(_ s: String) -> Bool { matches(s, #"^[A-Za-z0-9._/]+$"#) }
    /// `android.permission.CAMERA`.
    public static func isValidPermission(_ s: String) -> Bool { matches(s, #"^[A-Za-z0-9._]+$"#) }
    /// `KEYCODE_BACK`, `66`.
    public static func isValidKey(_ s: String) -> Bool { matches(s, #"^[A-Za-z0-9_]+$"#, maxLength: 64) }

    static func require(_ ok: Bool, _ what: String, _ value: String) throws {
        guard ok else { throw AppDevError.invalid("\(what) '\(value.prefix(80))' contains characters that are not allowed") }
    }
}

/// Runs `body` over `items` with at most `limit` in flight and returns the results in item order.
/// The first error cancels the rest and is rethrown.
func boundedMap<T: Sendable, R: Sendable>(_ items: [T], limit: Int,
                                          _ body: @escaping @Sendable (Int, T) async throws -> R) async throws -> [R] {
    var results = [R?](repeating: nil, count: items.count)
    try await withThrowingTaskGroup(of: (Int, R).self) { group in
        var next = 0
        func addNext() {
            guard next < items.count else { return }
            let i = next, item = items[i]
            next += 1
            group.addTask { (i, try await body(i, item)) }
        }
        for _ in 0..<max(1, limit) { addNext() }
        while let (i, r) = try await group.next() {
            results[i] = r
            addNext()
        }
    }
    return results.compactMap { $0 }
}

/// Thread-safe list, for collecting what concurrent tasks finished.
final class LockedList<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ x: T) { lock.lock(); items.append(x); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

/// Which failures are worth another try, shared by the App Store Connect and Google Play clients.
enum HTTPRetry {
    /// Errors thrown before any response arrived: timeouts, dropped or refused connections, DNS.
    static func isTransient(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        switch e.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .secureConnectionFailed, .resourceUnavailable, .dataNotAllowed, .internationalRoamingOff:
            return true
        default: return false
        }
    }

    /// 429 is always safe to repeat (the request was refused). 5xx is repeated for idempotent methods only,
    /// because a POST that reached the server may already have created something.
    static func shouldRetry(status: Int, method: String) -> Bool {
        if status == 429 { return true }
        guard [500, 502, 503, 504].contains(status) else { return false }
        return method.uppercased() != "POST"
    }

    static func backoff(attempt: Int, retryAfter: Double? = nil) -> Double {
        retryAfter ?? min(30, pow(2, Double(attempt)))
    }
}
