import Testing
import Foundation
import JoinerProtocol
@testable import JoinerDaemonKit

@Suite struct InstructionWriteTests {
    func tmp() throws -> String {
        let d = NSTemporaryDirectory() + "iw-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }

    @Test func allowsProjectRelativeAndAbsolute() throws {
        let root = try tmp(), home = try tmp()
        let a = try InstructionWrite.validate(path: "AGENTS.md", projectRoot: root, accounts: [], home: home)
        #expect(a.hasSuffix("/AGENTS.md"))
        _ = try InstructionWrite.validate(path: root + "/.claude/rules/x.md", projectRoot: root, accounts: [], home: home)
        _ = try InstructionWrite.validate(path: home + "/.claude/CLAUDE.md", projectRoot: root, accounts: [], home: home)
        _ = try InstructionWrite.validate(path: home + "/.config/opencode/AGENTS.md", projectRoot: root, accounts: [], home: home)
    }

    @Test func allowsAccountConfigDir() throws {
        let root = try tmp(), home = try tmp(), cfg = try tmp()
        let acct = Account(id: "a", harnessID: "claude", label: "A", configDir: cfg)
        _ = try InstructionWrite.validate(path: cfg + "/CLAUDE.md", projectRoot: root, accounts: [acct], home: home)
        #expect(throws: InstructionWrite.Failure.self) {
            try InstructionWrite.validate(path: cfg + "/CLAUDE.md", projectRoot: root, accounts: [], home: home)
        }
    }

    @Test func rejectsEscapes() throws {
        let root = try tmp(), home = try tmp(), other = try tmp()
        #expect(throws: InstructionWrite.Failure.self) {
            try InstructionWrite.validate(path: "../outside.md", projectRoot: root, accounts: [], home: home)
        }
        #expect(throws: InstructionWrite.Failure.self) {
            try InstructionWrite.validate(path: "/etc/hosts", projectRoot: root, accounts: [], home: home)
        }
        // A sibling folder that shares the root's name as a prefix is not inside it.
        #expect(throws: InstructionWrite.Failure.self) {
            try InstructionWrite.validate(path: root + "-evil/a.md", projectRoot: root, accounts: [], home: home)
        }
        // A symlink inside the project that points out of it.
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: other)
        #expect(throws: InstructionWrite.Failure.self) {
            try InstructionWrite.validate(path: "link/new.md", projectRoot: root, accounts: [], home: home)
        }
        #expect(throws: InstructionWrite.Failure.insideGit) {
            try InstructionWrite.validate(path: ".git/config", projectRoot: root, accounts: [], home: home)
        }
    }

    @Test func writesAtomicallyAndCreatesFolders() throws {
        let root = try tmp(), home = try tmp()
        try InstructionWrite.write(path: ".claude/rules/swift.md", content: "hello", projectRoot: root, accounts: [], home: home)
        #expect(try String(contentsOfFile: root + "/.claude/rules/swift.md", encoding: .utf8) == "hello")
        try InstructionWrite.write(path: ".claude/rules/swift.md", content: "again", projectRoot: root, accounts: [], home: home)
        #expect(try String(contentsOfFile: root + "/.claude/rules/swift.md", encoding: .utf8) == "again")
    }
}
