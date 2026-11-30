import Foundation
import Testing
@testable import JoinerBrowser

// Security review (Nov 10): inputs that got past the allowlist before the fix.

/// `*.com.` passed the "wildcard must name a domain" rule (it contains a dot) and matched every .com
/// site through its trailing-dot spelling, which Chrome keeps in the URL it reports.
@Test func wildcardGrantsMustNameARealDomain() {
    var a = OriginAllowlist(defaults: [])
    a.add("*.com.")
    #expect(a.allows("https://evil.com./"))   // what the grant would have opened up
    for bad in ["*.com.", "https://*.com.", "*..com", "*.example..com", "*.0.0.1", "*.168.1.1:80", "*.com.:443"] {
        #expect(OriginAllowlist.agentGrantRefusal(bad) != nil, "\(bad)")
    }
    for ok in ["*.example.com", "*.example.com:8443", "*.a.b.example.io"] {
        #expect(OriginAllowlist.agentGrantRefusal(ok) == nil, "\(ok)")
    }
}

/// Parser differentials that must fail closed (Foundation rejects them, or reads the host Chrome would).
@Test func oddURLSpellingsFailClosed() {
    var a = OriginAllowlist()
    a.add("example.com")
    #expect(!a.allows("http://evil.com\t.example.com/"))
    #expect(!a.allows("http://example.com\n.evil.com/"))
    #expect(!a.allows("http://example.com./"))
    #expect(!a.allows("http://0x7f.1/") && !a.allows("http://2130706433/") && !a.allows("http://[::ffff:7f00:1]/"))
    #expect(!a.allows("http://[::]/") && !a.allows("http://0.0.0.0/"))
    #expect(!a.allows("//evil.com/") && !a.allows("view-source:https://example.com/"))
    #expect(a.allows("HTTPS://EXAMPLE.COM/") && a.allows("https://%65xample.com/"))
}
