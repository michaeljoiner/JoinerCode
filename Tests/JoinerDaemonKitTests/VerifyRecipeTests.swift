import Foundation
import Testing
@testable import JoinerDaemonKit

/// The per-project verify recipe (`.joiner/verify.md`) that agents read and keep current.
struct VerifyRecipeTests {
    private func tempRoot(app: Bool = true) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("verify-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if app { try Data("name: App\n".utf8).write(to: dir.appendingPathComponent("project.yml")) }
        return dir.path
    }

    @Test func addReplacesThePlaceholderThenAppendsAndSkipsRepeats() throws {
        var text = try #require(VerifyRecipe.adding("Settings: open myapp://settings", to: .screens, in: VerifyRecipe.template))
        #expect(text.contains("## Screens\nHow to open each screen directly: a deep link, a debug launch argument, or the taps from launch.\n- Settings: open myapp://settings\n"))
        text = try #require(VerifyRecipe.adding("- Paywall: launch with -screen paywall", to: .screens, in: text))
        #expect(text.contains("- Settings: open myapp://settings\n- Paywall: launch with -screen paywall\n\n## Before saying done"))
        #expect(VerifyRecipe.adding("settings: open MYAPP://settings", to: .screens, in: text) == nil)
        // Other sections keep their placeholder.
        #expect(text.contains("## Notes\n- (not written yet)"))
    }

    @Test func addMakesAMissingSectionAndFoldsLines() throws {
        let text = try #require(VerifyRecipe.adding("Use the\nstaging server", to: .notes, in: "# Verify recipe\n\n## Screens\n- Home: launch\n"))
        #expect(text.hasSuffix("## Screens\n- Home: launch\n\n## Notes\n- Use the staging server\n"))
        #expect(VerifyRecipe.adding("   ", to: .notes, in: text) == nil)
    }

    @Test func toolReadsAddsAndSavesInTheCheckout() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let first = Daemon.verifyRecipeTool(root: root, action: nil, section: nil, entry: nil, content: nil)
        #expect(first.ok && first.text.contains("No recipe yet") && first.text.contains("## Screens"))
        #expect(VerifyRecipe.read(root: root) == nil)   // reading never writes

        let added = Daemon.verifyRecipeTool(root: root, action: "add", section: "build", entry: "xcodebuild -scheme App", content: nil)
        #expect(added.ok && added.text.contains("Build and launch"))
        #expect(VerifyRecipe.read(root: root)?.contains("## Build and launch\nHow to build") == true)
        #expect(Daemon.verifyRecipeTool(root: root, action: "add", section: "build", entry: "xcodebuild -scheme App", content: nil).text.contains("already"))
        #expect(!Daemon.verifyRecipeTool(root: root, action: "add", section: "sideways", entry: "x", content: nil).ok)

        #expect(!Daemon.verifyRecipeTool(root: root, action: "save", section: nil, entry: nil, content: "just a line").ok)
        let saved = Daemon.verifyRecipeTool(root: root, action: "save", section: nil, entry: nil, content: "# Verify recipe\n\n## Screens\n- Home: launch")
        #expect(saved.ok)
        #expect(VerifyRecipe.read(root: root) == "# Verify recipe\n\n## Screens\n- Home: launch\n")
        #expect(!Daemon.verifyRecipeTool(root: root, action: "save", section: nil, entry: nil,
                                                    content: "# R\n" + String(repeating: "x", count: 70_000)).ok)
    }

    @Test func instructionsOnlyInAppProjects() throws {
        let app = try tempRoot(), other = try tempRoot(app: false)
        defer { try? FileManager.default.removeItem(atPath: app); try? FileManager.default.removeItem(atPath: other) }
        #expect(VerifyRecipe.instructionHint(root: other).isEmpty)
        #expect(VerifyRecipe.instructionHint(root: app).contains("no verify recipe yet"))
        try VerifyRecipe.save(root: app, content: "# Verify recipe")
        #expect(VerifyRecipe.instructionHint(root: app).contains("Follow it"))
    }
}
