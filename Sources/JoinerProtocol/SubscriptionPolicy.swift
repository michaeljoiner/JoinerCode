import Foundation

/// Who issues the login an account uses.
public enum AccountProvider: String, Codable, Sendable, CaseIterable, Hashable {
    case anthropic, openai, google, github, cursor, opencode, other

    /// A provider this build doesn't know (sent by a newer daemon) decodes as `.other`.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AccountProvider(rawValue: raw) ?? .other
    }

    public var displayName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .google: "Google"
        case .github: "GitHub"
        case .cursor: "Cursor"
        case .opencode: "OpenCode"
        case .other: "Other"
        }
    }

    /// What the subscription is called in the UI.
    public var subscriptionName: String {
        switch self {
        case .anthropic: "Claude Pro, Max or Team"
        case .openai: "ChatGPT Plus or Pro"
        case .google: "Google AI Pro, Ultra or Code Assist"
        case .github: "GitHub Copilot"
        case .cursor: "Cursor"
        case .opencode: "OpenCode Zen or Go"
        case .other: "Other"
        }
    }
}

/// How the account signs in.
public enum AccountAuth: String, Codable, Sendable, CaseIterable, Hashable {
    case subscription, apiKey

    /// Unknown values decode as the stricter one.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AccountAuth(rawValue: raw) ?? .subscription
    }

    public var displayName: String { self == .subscription ? "Subscription" : "API key" }
}

/// Which harnesses each provider's terms let a login be used in. One table, checked 2026-10-29. It is
/// advice from the terms as read on that date, not legal advice; combinations not listed are treated as
/// not allowed.
public enum SubscriptionPolicy {
    public static let checked = "2026-10-29"

    public struct Rule: Sendable, Hashable {
        public var provider: AccountProvider
        public var auth: AccountAuth
        /// Harness ids the login may be used in.
        public var harnesses: [HarnessID]
        /// One line shown when another harness is chosen.
        public var reason: String
        public var source: String
        public var checked: String
    }

    public static let rules: [Rule] = [
        Rule(provider: .anthropic, auth: .subscription, harnesses: ["claude"],
             reason: "Anthropic doesn't permit Claude Pro, Max or Team logins outside Claude Code.",
             source: "https://code.claude.com/docs/en/legal-and-compliance", checked: checked),
        Rule(provider: .openai, auth: .subscription, harnesses: ["codex", "opencode", "opencode2", "pi"],
             reason: "OpenAI allows ChatGPT sign-in only in Codex, OpenCode and Pi. Not confirmed as allowed by OpenAI's terms elsewhere.",
             source: "https://flaviocopes.com/sign-in-with-chatgpt/", checked: checked),
        Rule(provider: .google, auth: .subscription, harnesses: ["agy"],
             reason: "Google allows AI Pro, Ultra and Code Assist logins only in Antigravity.",
             source: "https://antigravity.google/terms/", checked: checked),
        Rule(provider: .github, auth: .subscription, harnesses: ["opencode", "opencode2"],
             reason: "Not confirmed as allowed by GitHub's terms. Copilot officially supports OpenCode.",
             source: "https://github.blog/changelog/2026-01-16-github-copilot-now-supports-opencode/", checked: checked),
        Rule(provider: .cursor, auth: .subscription, harnesses: ["cursor-agent"],
             reason: "Cursor plans are for Cursor's own agent only.",
             source: "https://forum.cursor.com/t/does-using-oh-my-pi-s-cursor-provider-or-an-openai-compatible-proxy-to-the-same-endpoints-violate-cursor-s-tos/167778", checked: checked),
        Rule(provider: .opencode, auth: .subscription, harnesses: ["opencode", "opencode2"],
             reason: "OpenCode Zen and Go are for OpenCode.",
             source: "https://opencode.ai/docs/providers/", checked: checked),
        // API keys: any harness that can use that provider's models.
        Rule(provider: .anthropic, auth: .apiKey, harnesses: ["claude", "opencode", "opencode2", "pi"],
             reason: "This harness doesn't use Anthropic API keys.",
             source: "https://www.anthropic.com/legal/commercial-terms", checked: checked),
        Rule(provider: .openai, auth: .apiKey, harnesses: ["codex", "opencode", "opencode2", "pi"],
             reason: "This harness doesn't use OpenAI API keys.",
             source: "https://openai.com/policies/business-terms/", checked: checked),
        Rule(provider: .google, auth: .apiKey, harnesses: ["opencode", "opencode2", "pi"],
             reason: "This harness doesn't use Gemini or Vertex API keys.",
             source: "https://ai.google.dev/gemini-api/terms", checked: checked),
        Rule(provider: .opencode, auth: .apiKey, harnesses: ["opencode", "opencode2"],
             reason: "OpenCode Zen keys work in OpenCode only.",
             source: "https://opencode.ai/docs/providers/", checked: checked),
        Rule(provider: .cursor, auth: .apiKey, harnesses: ["cursor-agent"],
             reason: "Cursor keys work in Cursor's own agent only.",
             source: "https://forum.cursor.com/t/does-using-oh-my-pi-s-cursor-provider-or-an-openai-compatible-proxy-to-the-same-endpoints-violate-cursor-s-tos/167778", checked: checked),
    ]

    public static func rule(provider: AccountProvider, auth: AccountAuth) -> Rule? {
        rules.first { $0.provider == provider && $0.auth == auth }
    }

    /// Provider `.other` is a login this table can't judge (a company gateway, a local model); it is
    /// the user's own responsibility and is never blocked.
    public static func allows(provider: AccountProvider, auth: AccountAuth, harness: HarnessID) -> Bool {
        if provider == .other { return true }
        return rule(provider: provider, auth: auth)?.harnesses.contains(harness) ?? false
    }

    /// Nil when allowed; otherwise a one-line reason.
    public static func reason(provider: AccountProvider, auth: AccountAuth, harness: HarnessID) -> String? {
        if allows(provider: provider, auth: auth, harness: harness) { return nil }
        if let r = rule(provider: provider, auth: auth) {
            // Subscription rules carry their own wording; API key rules read the same way.
            return r.reason
        }
        return "Not confirmed as allowed by \(provider.displayName)'s terms."
    }

    public static func source(provider: AccountProvider, auth: AccountAuth) -> URL? {
        rule(provider: provider, auth: auth).flatMap { URL(string: $0.source) }
    }

    // MARK: Accounts

    /// What an account saved before providers existed most likely is, from its harness.
    public static func inferred(harness: HarnessID) -> (AccountProvider, AccountAuth) {
        switch harness {
        case "claude": (.anthropic, .subscription)
        case "codex", "pi": (.openai, .subscription)
        case "agy": (.google, .subscription)
        case "opencode", "opencode2": (.opencode, .subscription)
        case "cursor-agent": (.cursor, .subscription)
        default: (.other, .apiKey)
        }
    }

    /// Logins this table allows in the harness, for the add-account form.
    public static func allowedLogins(for harness: HarnessID) -> [(AccountProvider, AccountAuth)] {
        AccountProvider.allCases.filter { $0 != .other }.flatMap { p in
            AccountAuth.allCases.filter { allows(provider: p, auth: $0, harness: harness) }.map { (p, $0) }
        }
    }

    /// Why this account can't be used for this harness; nil when it can.
    public static func refusal(account: Account, harness: HarnessID) -> String? {
        if HarnessRetirement.current(account.harnessID) != HarnessRetirement.current(harness) {
            return "This account belongs to another harness. Each harness keeps its own login."
        }
        return reason(provider: account.effectiveProvider, auth: account.effectiveAuth, harness: harness)
    }

    /// What to do in the harness's own sign-in.
    public static func loginHint(harness: HarnessID, provider: AccountProvider, auth: AccountAuth) -> String {
        if auth == .apiKey {
            switch harness {
            case "claude": return "Set the key in Claude Code, or type /login and choose the Console option."
            case "codex": return "Run codex login --with-api-key, or type your key when it asks."
            case "opencode", "opencode2": return "Type /connect and choose \(provider.displayName)."
            case "pi": return "Type /login and choose a provider, or set its API key variable."
            default: return "Sign in inside \(harness)."
            }
        }
        switch (harness, provider) {
        case ("claude", _): return "Type /login and choose your Claude account."
        case ("codex", _): return "Choose Sign in with ChatGPT when Codex asks."
        case ("opencode", .openai), ("opencode2", .openai): return "Type /connect and choose ChatGPT."
        case ("opencode", .github), ("opencode2", .github): return "Type /connect and choose GitHub Copilot."
        case ("opencode", _), ("opencode2", _): return "Type /connect and choose OpenCode Zen or Go."
        case ("pi", _): return "Type /login and choose ChatGPT Plus/Pro (Codex)."
        case ("agy", _): return "Sign in with your Google account when Antigravity asks."
        default: return "Sign in inside the harness."
        }
    }
}

extension Account {
    /// The provider, or one inferred from the harness for accounts saved before providers existed.
    public var effectiveProvider: AccountProvider { provider ?? SubscriptionPolicy.inferred(harness: harnessID).0 }
    public var effectiveAuth: AccountAuth { auth ?? SubscriptionPolicy.inferred(harness: harnessID).1 }

    /// Nil when this account may run `harness`; otherwise a one-line reason.
    public func refusal(for harness: HarnessID) -> String? { SubscriptionPolicy.refusal(account: self, harness: harness) }
    public func isAllowed(for harness: HarnessID) -> Bool { refusal(for: harness) == nil }
}
