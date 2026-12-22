import Foundation
import JoinerProtocol

// Workspace tools: changes, PR/CI. Read-only and scoped to the caller's own checkout or worktree.
// The daemon answers them because it knows each session's directory and base ref.
extension ToolCatalog {
    static let workspace: [ToolDefinition] = [
        makeTool("changes_list", "List my changes", .workspace,
                 "Lists the files changed in your checkout against its base (added, modified, deleted, renamed with line counts).",
                 [], .readOnlyTool, timeout: 60),
        makeTool("changes_diff", "Diff one file", .workspace,
                 "Returns the unified diff of one changed file in your checkout.",
                 [str("path", "File path relative to your checkout.", req: true)], .readOnlyTool, timeout: 60),
        makeTool("pr_status", "Pull request status", .workspace,
                 "Returns the pull request for your branch: state, checks passed, failing checks and auto-merge.",
                 [], .readOnlyTool, timeout: 60),
        makeTool("verify_recipe", "Verify recipe", .workspace,
                 "Reads or updates this project's verify recipe (.joiner/verify.md, checked in): how to build and launch the app, a test account, how to open each screen, and what to check before saying a change is done. Read it before checking app changes; when a step is wrong or you find a quicker way to a screen, add or fix it. With no recipe yet, read returns a starter.",
                 [str("action", "read (default), add (one line to a section), or save (the whole recipe).", oneOf: ["read", "add", "save"]),
                  str("section", "For add: build, account, screens, checks or notes.", oneOf: ["build", "account", "screens", "checks", "notes"]),
                  str("entry", "For add: one line, such as \"Settings: open myapp://settings (debug builds)\"."),
                  str("content", "For save: the whole recipe in Markdown, starting with a # heading.")],
                 .mutating, timeout: 30),
        makeTool("pr_comments", "Pull request review comments", .workspace,
                 "Returns the reviews, line comments and conversation comments on your branch's pull request, so you can address them.",
                 [], .readOnlyTool, timeout: 90),
    ]
}
