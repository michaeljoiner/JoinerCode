import Foundation
import Testing
@testable import JoinerProtocol

/// Which option a notification's Allow and Deny buttons choose. A wrong pick answers a permission
/// prompt the opposite way: Deny once sent "Yes, don't ask again".
struct AttentionOptionRoleTests {
    private func permission(_ options: [AttentionOption]) -> Attention {
        Attention(sessionID: "s", kind: .permission, title: "Run rm -rf build?", options: options)
    }

    @Test func denyIsNeverTheStandingApproval() {
        // The shape the daemon builds for Claude: Yes, Yes don't ask again, No.
        let a = permission([
            AttentionOption(id: "yes", label: "Yes", keystrokes: "1", isPrimary: true, role: .allow),
            AttentionOption(id: "always", label: "Yes, don't ask again", keystrokes: "2", role: .allowAlways),
            AttentionOption(id: "no", label: "No", keystrokes: "\u{1b}", role: .deny),
        ])
        #expect(a.denyOption?.id == "no")
        #expect(a.allowOption?.id == "yes")
    }

    @Test func olderDaemonWithoutRolesStillFindsDeny() {
        let a = permission([
            AttentionOption(id: "yes", label: "Yes", keystrokes: "1", isPrimary: true),
            AttentionOption(id: "always", label: "Yes, don't ask again", keystrokes: "2"),
            AttentionOption(id: "no", label: "No", keystrokes: "\u{1b}"),
        ])
        #expect(a.denyOption?.id == "no")
        #expect(a.allowOption?.id == "yes")
    }

    @Test func hookShapedOptionsWithoutRoles() {
        let a = permission([
            AttentionOption(id: "allow", label: "Allow", keystrokes: "1", isPrimary: true),
            AttentionOption(id: "allow-always", label: "Allow, don't ask again", keystrokes: "2"),
            AttentionOption(id: "deny", label: "Deny", keystrokes: "\u{1b}"),
        ])
        #expect(a.denyOption?.id == "deny")
    }

    @Test func noClearDenyMeansNoAnswer() {
        // Allow once and allow always only: nothing here refuses, so Deny must not pick either.
        let a = permission([
            AttentionOption(id: "once", label: "Allow once", keystrokes: "1", isPrimary: true),
            AttentionOption(id: "always", label: "Allow always", keystrokes: "2"),
        ])
        #expect(a.denyOption == nil)
        let withRoles = permission([
            AttentionOption(id: "once", label: "Allow once", keystrokes: "1", isPrimary: true, role: .allow),
            AttentionOption(id: "always", label: "Allow always", keystrokes: "2", role: .allowAlways),
        ])
        #expect(withRoles.denyOption == nil)
    }

    @Test func noPrimaryMeansNoAllow() {
        let a = permission([
            AttentionOption(id: "no", label: "Deny", keystrokes: "\u{1b}"),
            AttentionOption(id: "yes", label: "Allow", keystrokes: "1"),
        ])
        #expect(a.allowOption == nil)
        #expect(a.denyOption?.id == "no")
    }

    @Test func questionsHaveNoAllowOrDeny() {
        let q = Attention(sessionID: "s", kind: .question, title: "Which one?", options: [
            AttentionOption(id: "a", label: "A", keystrokes: "1", isPrimary: true),
            AttentionOption(id: "b", label: "B", keystrokes: "2"),
        ])
        #expect(q.denyOption == nil)
        #expect(q.allowOption == nil)
    }

    @Test func everythingButDenyCountsAsAllowing() {
        let a = permission([
            AttentionOption(id: "yes", label: "Yes", keystrokes: "1", isPrimary: true, role: .allow),
            AttentionOption(id: "always", label: "Yes, don't ask again", keystrokes: "2", role: .allowAlways),
            AttentionOption(id: "no", label: "No", keystrokes: "\u{1b}", role: .deny),
        ])
        #expect(a.isAllowing(a.options[0]))
        #expect(a.isAllowing(a.options[1]))
        #expect(!a.isAllowing(a.options[2]))
    }

    @Test func unknownRoleDecodesAsOther() throws {
        let json = #"{"id":"x","label":"X","keystrokes":"1","isPrimary":false,"role":"somethingNew"}"#
        let o = try JSONDecoder().decode(AttentionOption.self, from: Data(json.utf8))
        #expect(o.role == .other)
        let old = #"{"id":"x","label":"X","keystrokes":"1","isPrimary":false}"#
        #expect(try JSONDecoder().decode(AttentionOption.self, from: Data(old.utf8)).role == nil)
    }
}
