import Foundation
import Testing
@testable import JoinerProtocol

@Suite struct SubscriptionPolicyTests {
    typealias P = SubscriptionPolicy

    @Test func claudeSubscriptionOnlyInClaude() {
        #expect(P.allows(provider: .anthropic, auth: .subscription, harness: "claude"))
        for h in ["codex", "opencode", "opencode2", "pi", "agy", "generic"] {
            #expect(!P.allows(provider: .anthropic, auth: .subscription, harness: h))
        }
        #expect(P.reason(provider: .anthropic, auth: .subscription, harness: "opencode")?.contains("Anthropic") == true)
    }

    @Test func chatGPTSubscriptionInCodexOpenCodeAndPi() {
        for h in ["codex", "opencode", "opencode2", "pi"] { #expect(P.allows(provider: .openai, auth: .subscription, harness: h)) }
        for h in ["claude", "agy", "generic"] {
            #expect(!P.allows(provider: .openai, auth: .subscription, harness: h))
        }
    }

    @Test func googleSubscriptionOnlyInAntigravity() {
        for h in ["agy"] { #expect(P.allows(provider: .google, auth: .subscription, harness: h)) }
        for h in ["claude", "codex", "opencode", "pi"] { #expect(!P.allows(provider: .google, auth: .subscription, harness: h)) }
    }

    @Test func copilotOnlyInOpenCodeAndNotConfirmedElsewhere() {
        #expect(P.allows(provider: .github, auth: .subscription, harness: "opencode"))
        #expect(!P.allows(provider: .github, auth: .subscription, harness: "pi"))
        #expect(P.reason(provider: .github, auth: .subscription, harness: "pi")?.hasPrefix("Not confirmed as allowed by GitHub's terms.") == true)
    }

    @Test func cursorAndOpenCodeSubscriptions() {
        #expect(P.allows(provider: .cursor, auth: .subscription, harness: "cursor-agent"))
        #expect(!P.allows(provider: .cursor, auth: .subscription, harness: "pi"))
        #expect(P.allows(provider: .opencode, auth: .subscription, harness: "opencode"))
        #expect(!P.allows(provider: .opencode, auth: .subscription, harness: "claude"))
    }

    @Test func apiKeysWorkWhereTheHarnessSupportsTheProvider() {
        #expect(P.allows(provider: .anthropic, auth: .apiKey, harness: "claude"))
        #expect(P.allows(provider: .anthropic, auth: .apiKey, harness: "opencode"))
        #expect(P.allows(provider: .anthropic, auth: .apiKey, harness: "pi"))
        #expect(!P.allows(provider: .anthropic, auth: .apiKey, harness: "codex"))
        #expect(P.allows(provider: .openai, auth: .apiKey, harness: "codex"))
        #expect(P.allows(provider: .google, auth: .apiKey, harness: "opencode2"))
        #expect(P.allows(provider: .opencode, auth: .apiKey, harness: "opencode"))
        #expect(!P.allows(provider: .opencode, auth: .apiKey, harness: "pi"))
    }

    @Test func everyRuleCarriesASourceAndTheCheckDate() {
        for r in P.rules {
            #expect(URL(string: r.source)?.scheme == "https")
            #expect(r.checked == "2026-10-29")
            #expect(!r.reason.isEmpty)
        }
    }

    @Test func oldAccountJSONDecodesAndInfersFromTheHarness() throws {
        let json = ##"{"id":"a","harnessID":"claude","label":"Work","colorHex":"#fff"}"##
        let a = try JSONDecoder().decode(Account.self, from: Data(json.utf8))
        #expect(a.provider == nil && a.auth == nil)
        #expect(a.effectiveProvider == .anthropic && a.effectiveAuth == .subscription)
        #expect(a.isAllowed(for: "claude"))
        #expect(!a.isAllowed(for: "opencode"))
        let codex = try JSONDecoder().decode(Account.self, from: Data(##"{"id":"c","harnessID":"codex","label":"x","colorHex":"#fff"}"##.utf8))
        #expect(codex.effectiveProvider == .openai)
        #expect(codex.isAllowed(for: "codex"))
    }

    @Test func unknownProviderDecodesAsOther() throws {
        let json = ##"{"id":"a","harnessID":"pi","label":"x","colorHex":"#fff","provider":"mistral","auth":"apiKey"}"##
        let a = try JSONDecoder().decode(Account.self, from: Data(json.utf8))
        #expect(a.provider == .other && a.auth == .apiKey)
        let round = try JSONDecoder().decode(Account.self, from: JSONEncoder().encode(Account(harnessID: "pi", label: "y", provider: .openai, auth: .subscription)))
        #expect(round.provider == .openai && round.auth == .subscription)
    }

    @Test func accountOfAnotherHarnessIsRefused() {
        let a = Account(harnessID: "opencode", label: "x", provider: .openai, auth: .subscription)
        #expect(a.isAllowed(for: "opencode"))
        #expect(a.refusal(for: "codex") != nil)
    }

    @Test func pickerSkipsAccountsThePolicyForbids() {
        let bad = Account(id: "bad", harnessID: "opencode", label: "a", provider: .anthropic, auth: .subscription)
        let good = Account(id: "good", harnessID: "opencode", label: "b", provider: .openai, auth: .subscription)
        let p = AccountPicker.pick([bad, good], harnessID: "opencode", preferred: "bad")
        #expect(p.account?.id == "good")
        #expect(AccountPicker.pick([bad], harnessID: "opencode").account == nil)
    }
}
