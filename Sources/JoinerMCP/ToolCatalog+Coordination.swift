import Foundation
import JoinerProtocol

// Coordination tools: peers, board, file claims, messages, proposals, coordinator-only spawn/stop.
// The daemon answers these itself because they need its state; the bridge only lists and forwards them.
extension ToolCatalog {
    /// Tools only a session with role coordinator may see or call.
    public static let coordinatorOnlyToolNames: Set<String> = ["agent_spawn", "agent_stop"]

    /// Every tool the daemon handles itself (coordination and workspace groups).
    public static let daemonHandledToolNames: Set<String> = Set((coordination + workspace).map(\.name))

    /// Tools visible to a role: workers lose the coordinator-only ones.
    public static func visible(_ tools: [ToolDefinition], coordinator: Bool) -> [ToolDefinition] {
        coordinator ? tools : tools.filter { !coordinatorOnlyToolNames.contains($0.name) }
    }

    private static func arrayOfObjects(_ name: String, _ desc: String, fields: [Param]) -> Param {
        prop("array", name, desc, req: false, extra: ["items": obj(fields)])
    }

    static let coordination: [ToolDefinition] = [
        makeTool("peers_list", "List peer agents", .coordination,
                 "Lists the other agents working in this project: title, harness, state, what each is doing, its task, the paths it has claimed, device lease, heavy job, branch and change counts. Call it before starting work that could overlap with someone else.",
                 [], .readOnlyTool, timeout: 15),
        makeTool("task_list", "List board tasks", .coordination,
                 "Lists this project's open board tasks (pending, in progress, review) with blockers and assignee. Done tasks are counted, not listed; pass status \"done\" or \"all\" to see them.",
                 [str("status", "Only tasks in this status, or all.", oneOf: ["pending", "in_progress", "review", "done", "all"]),
                  int("limit", "Most tasks to list, newest first kept. Default 100.")],
                 .readOnlyTool, timeout: 15),
        makeTool("task_get", "Get a task", .coordination,
                 "Returns one task in full (body, blockers, assignee, note, handoff, last verifier verdict). Use the number (12 or #12) or the id.",
                 [str("id", "Task number or id. Leave it out for your one task in progress.")], .readOnlyTool, timeout: 15),
        makeTool("task_create", "Create a task", .coordination,
                 "Adds a task to the project board. blocked_by lists tasks that must be done first (numbers or ids).",
                 [str("title", "Short title.", req: true), str("body", "What needs doing and how to tell it is done."),
                  strs("blocked_by", "Task numbers or ids that block this one."),
                  bool("trivial", "Small enough to skip the scout handoff and the verifier.")], .mutating, timeout: 15),
        makeTool("task_claim", "Claim a task", .coordination,
                 "Takes a pending task for yourself and marks it in progress. Fails when it is blocked or another agent has it. Do this before starting work on a board task.",
                 [str("id", "Task number or id.", req: true)], .mutating, timeout: 15),
        makeTool("task_update", "Update a task", .coordination,
                 "Changes the status and or the note of a task you hold. The coordinator can change any task.",
                 [str("id", "Task number or id.", req: true),
                  str("status", "New status.", oneOf: ["pending", "in_progress", "review", "done"]),
                  str("note", "Progress note shown on the board."),
                  str("handoff", "Replaces the task's handoff: files to touch with line ranges, how to check, what done means, risks."),
                  bool("trivial", "Coordinator: mark the task small enough to skip the scout handoff and the verifier.")], .mutating, timeout: 15),
        makeTool("task_complete", "Complete a task", .coordination,
                 "Moves your task to review with a short summary of what changed. In a project with a coordinator JoinerCode then runs the project's test command and a verifier on another model reads the diff: a pass marks it done, problems come back to you as a message. Otherwise a person or the coordinator marks it done.",
                 [str("id", "Task number or id. Leave it out for your one task in progress."), str("summary", "What you did and what to check.", req: true)],
                 .mutating, timeout: 15),
        makeTool("claim_files", "Claim files", .coordination,
                 "Tells other agents which paths you are editing so they stay out. Patterns are relative to the project root and support **, * and ?. Claims last 15 minutes and renew when you edit. Your first edit in a folder claims the files directly in it (not its subfolders) automatically.",
                 [strs("patterns", "Globs such as Timer/** or Sources/App/*.swift.", req: true),
                  int("ttl_minutes", "How long to hold them, 1 to 240. Default 15.")], .mutating, timeout: 15),
        makeTool("release_files", "Release files", .coordination,
                 "Gives up your claims, either the listed patterns or all of them.",
                 [strs("patterns", "Patterns to release. Omit to release everything you hold.")], .idempotentMutating, timeout: 15),
        makeTool("message_send", "Message a peer", .coordination,
                 "Sends a message to another agent in this project, by title or id. It arrives labeled with your name as coming from another agent, not from the user, so don't start it with your own name. Keep it short and specific: what you need or what changed, and any task number. Use urgent only when the peer must see it before its next step.",
                 [str("to", "Peer title or session id; several separated by commas, or \"all\" for every other agent in the project. An agent still waiting for the user's approval gets it when it starts.", req: true),
                  str("body", "The message.", req: true),
                  bool("urgent", "Deliver at the peer's next tool call even mid-turn.")], .mutating, timeout: 15),
        makeTool("inbox_read", "Read inbox", .coordination,
                 "Returns and clears messages from other agents that could not reach you directly. Messages you already received in the conversation are not repeated.", [], .mutating, timeout: 15),
        makeTool("lease_acquire", "Take a shared resource", .coordination,
                 "Takes a named lease on something only one agent should use at a time and that isn't a file or a simulator: a phone on the desk, a test account, a hardware rig. If someone holds it you join a queue and get a message the moment it's yours, so don't poll or sleep. Release it with lease_release as soon as you're done; it also passes on if your session ends.",
                 [str("name", "Short name everyone uses for it, e.g. phone.", req: true),
                  str("note", "What you're doing with it, shown to the others."),
                  int("expected_minutes", "About how long you'll hold it.")], .mutating, timeout: 15),
        makeTool("lease_release", "Release a shared resource", .coordination,
                 "Gives up a lease you hold (the next agent in line gets it and is told) or leaves its queue.",
                 [str("name", "The lease name.", req: true)], .mutating, timeout: 15),
        makeTool("lease_list", "Who holds shared resources", .coordination,
                 "Lists the leases held in this project: who holds each, for how long, what for, and who is waiting.",
                 [], .readOnlyTool, timeout: 15),
        makeTool("idea_propose", "Propose an idea", .coordination,
                 "Suggests new work to the user. Nothing happens until the user approves. On approval the tasks are created and one agent is started per spawn entry.",
                 [str("title", "Short title.", req: true), str("body", "Why this is worth doing."),
                  strs("tasks", "Task titles to add to the board."),
                  arrayOfObjects("spawn", "Agents to start on approval.", fields: [
                      str("harness", "Harness id: claude, codex, opencode2, agy or pi.", req: true),
                      str("title", "Agent title.", req: true), str("prompt", "First prompt for the agent.", req: true)])],
                 .mutating, timeout: 15),
        makeTool("propose_instruction_edit", "Propose instruction edit", .coordination,
                 "Suggests a change to an instruction file (CLAUDE.md, AGENTS.md, a rules file). The diff is a unified diff that applies from the project root. Nothing is written until the user approves.",
                 [str("path", "Path of the file, relative to the project root.", req: true),
                  str("diff", "Unified diff.", req: true), str("rationale", "Why the change helps.", req: true)],
                 .mutating, timeout: 15),
        makeTool("accounts_list", "List accounts", .coordination,
                 "Lists the accounts each harness can run under (Claude Code seats and the like) with how much of their 5 hour and weekly windows is used, when those reset, which is the project's default and which agents run on each. Use it before agent_spawn to spread work across accounts.",
                 [str("harness", "Only this harness's accounts (claude, codex, agy...).")], .readOnlyTool, timeout: 15),
        makeTool("agent_spawn", "Start an agent", .coordination,
                 "Coordinator only. Asks for a new worker agent. The user approves it first unless this project auto-approves. At most 4 workers run per project; workers cannot start agents.",
                 [str("harness", "Harness id: claude, codex, opencode2, agy or pi. Defaults to the replaced agent's, else the named account's, else yours."),
                  str("title", "Short agent title (also its name for message_send). Defaults to the replaced agent's with replaces."),
                  str("replaces", "An agent this one takes over from (title or id, running or ended): it gets a brief of what that agent had open, said last and told the others, and takes over its unfinished tasks. A running one is stopped first."),
                  str("prompt", "The worker's first prompt: goal, files, how to finish.", req: true),
                  str("account", "Account to run it under: a name from accounts_list (\"Seat 3\") or \"auto\" for the one with the most usage left. Leave out for the project's default, which already moves to the roomiest account when the default is over 85% used."),
                  str("task_id", "Board task the worker should take."),
                  str("model", "Model alias or id (fable, opus, sonnet, haiku for Claude; a listed id such as gpt-6.3-astra for Codex, and a loose name like \"Astra 6.3\" is matched to it). Leave out for the project's default."),
                  str("effort", "Effort level the harness knows (low, medium, high, xhigh, max for Claude). Leave out for the default."),
                  bool("worktree", "Run in its own git worktree. Default true."),
                  bool("scout", "Have the worker map the task and write a handoff into it before working. Default: on unless the prompt is short and names its files, or the task is trivial.")], .mutating, timeout: 60),
        makeTool("agent_stop", "Stop an agent", .coordination,
                 "Coordinator only. Stops a worker by title or id.",
                 [str("id", "Worker title or session id.", req: true)], .mutating, timeout: 15),
    ]
}
