@file:UseSerializers(InstantSerializer::class)

package com.joinercode.android.protocol

import kotlinx.serialization.Serializable
import kotlinx.serialization.UseSerializers
import java.time.Instant

// Ported from Sources/JoinerProtocol (Models.swift, Coordination.swift, Subagents.swift). Every field has a
// default and enums travel as their raw strings, so a missing field or a value a newer Mac adds decodes
// instead of failing the whole snapshot. Read enums through the typed helpers.

@Serializable
data class Project(
    val id: String,
    val name: String = "",
    val kind: String = "other",
    val rootPath: String = "",
    val colorHex: String = "#2F6BFF",
    val defaultAccounts: Map<String, String> = emptyMap(),
    val defaultTools: List<String> = emptyList(),
    val createdAt: Instant = Instant.EPOCH,
    val lastActiveAt: Instant = Instant.EPOCH,
    val autoApproveAgents: Boolean? = null,
    val sortIndex: Int? = null,
    /** Where its builds run. Null means offer (build here, offer a build computer when this one is busy). */
    val buildRouting: BuildRouting? = null,
) {
    companion object {
        /** The built-in project for one-off agents. The Mac makes it on the first `newSession` that names it; it never gets a worktree or a coordinator. */
        const val GENERAL_ID = "joinercode-general"
        const val GENERAL_NAME = "General"

        /** The Mac sidebar's order: placed projects by `sortIndex`, then the rest oldest first. */
        fun sidebarOrder(list: List<Project>): List<Project> = list.sortedWith { a, b ->
            val x = a.sortIndex; val y = b.sortIndex
            when {
                x != null && y != null && x != y -> x.compareTo(y)
                x != null && y == null -> -1
                x == null && y != null -> 1
                else -> a.createdAt.compareTo(b.createdAt)
            }
        }
    }
}

@Serializable
data class UsageSnapshot(val windowLabel: String = "", val fraction: Double? = null, val resetsAt: Instant? = null)

@Serializable
data class Account(
    val id: String,
    val harnessID: String = "",
    val label: String = "",
    val colorHex: String = "#D97757",
    val usage: UsageSnapshot? = null,
    val weeklyUsage: UsageSnapshot? = null,
    /** Who issued the login; null on older accounts (read [SubscriptionPolicy.provider]). */
    val provider: String? = null,
    /** "subscription" or "apiKey"; null on older accounts. */
    val auth: String? = null,
)

enum class SessionState(val raw: String, val label: String) {
    STARTING("starting", "Starting"),
    READY("ready", "Ready"),
    WORKING("working", "Working"),
    NEEDS_INPUT("needsInput", "Needs you"),
    WAITING_FOR_RESOURCES("waitingForResources", "Waiting"),
    DONE("done", "Done"),
    ERROR("error", "Error"),
    RATE_LIMITED("rateLimited", "Limit reached"),
    PARKED("parked", "Parked"),
    EXITED("exited", "Exited");

    companion object {
        /** A state this build doesn't know reads as working, as on iOS. */
        fun of(raw: String): SessionState = entries.firstOrNull { it.raw == raw } ?: WORKING
    }
}

@Serializable
data class UsageLimitHold(val since: Instant = Instant.EPOCH, val resetsAt: Instant? = null, val retryAt: Instant? = null) {
    val until: Instant? get() = resetsAt ?: retryAt
}

@Serializable
data class SessionMetrics(
    val model: String? = null,
    val effort: String? = null,
    val contextPercent: Double? = null,
    val cacheHitPercent: Double? = null,
    val costUSD: Double? = null,
)

@Serializable
data class WorktreeInfo(val path: String = "", val branch: String = "", val baseRef: String = "")

@Serializable
data class ChangeSummary(val filesChanged: Int = 0, val insertions: Int = 0, val deletions: Int = 0)

@Serializable
data class PRStatus(
    val number: Int = 0,
    val url: String = "",
    val state: String = "open",
    val checksPassed: Int = 0,
    val checksTotal: Int = 0,
    val failing: List<String> = emptyList(),
)

@Serializable
data class Session(
    val id: String,
    val projectID: String = "",
    val harnessID: String = "",
    val accountID: String? = null,
    val title: String = "",
    val cwd: String = "",
    val state: String = "working",
    val lastMessage: String? = null,
    val startedAt: Instant = Instant.EPOCH,
    val updatedAt: Instant = Instant.EPOCH,
    val pid: Int? = null,
    val residentBytes: Long? = null,
    val tools: List<String> = emptyList(),
    val role: String? = null,
    val worktree: WorktreeInfo? = null,
    val changes: ChangeSummary? = null,
    val pr: PRStatus? = null,
    val metrics: SessionMetrics? = null,
    val taskID: String? = null,
    val activity: String? = null,
    val endReason: String? = null,
    val canResumeConversation: Boolean? = null,
    val runs: Int? = null,
    val model: String? = null,
    val effort: String? = null,
    val chatMode: Boolean? = null,
    val usageLimit: UsageLimitHold? = null,
    val titleSource: String? = null,
    val formerTitles: List<String>? = null,
    /** Reader v2: what the chat driver behind the session can do. Null from daemons without chatDriversV2. */
    val driverCapabilities: SessionDriverCapabilities? = null,
    val cacheHitRate: Double? = null,
    /** Messages the daemon holds for a busy session. */
    val queuedMessages: List<QueuedUserMessage>? = null,
    /** The permission mode the agent runs in now (one of `driverCapabilities.permissionModes`). */
    val permissionMode: String? = null,
    /** Chat mode: background shell commands and subagents the agent started, running and recently ended. */
    val backgroundTasks: List<SessionBackgroundTask>? = null,
) {
    val sessionState: SessionState get() = SessionState.of(state)
    val isCoordinator: Boolean get() = role == "coordinator"
    /** The name to show. A coordinator is always "Coordinator", as the Mac shows it, whatever its stored title says. */
    val displayTitle: String get() = if (isCoordinator) "Coordinator" else title
    /** Still alive: not exited and not ended (`SessionPresentation.isRunning`). */
    val isRunning: Boolean get() = sessionState != SessionState.EXITED && endReason == null
}

enum class OptionRole { ALLOW, ALLOW_ALWAYS, DENY, OTHER }

@Serializable
data class AttentionOption(
    val id: String,
    val label: String = "",
    val keystrokes: String = "",
    val isPrimary: Boolean = false,
    val role: String? = null,
) {
    /** A role this build doesn't know reads as other, never as allow or deny. */
    val optionRole: OptionRole? get() = when (role) {
        null -> null
        "allow" -> OptionRole.ALLOW
        "allowAlways" -> OptionRole.ALLOW_ALWAYS
        "deny" -> OptionRole.DENY
        else -> OptionRole.OTHER
    }
}

@Serializable
data class Attention(
    val id: String,
    val sessionID: String = "",
    val kind: String = "question",
    val title: String = "",
    val detail: String? = null,
    val options: List<AttentionOption> = emptyList(),
    val acceptsText: Boolean = false,
    val createdAt: Instant = Instant.EPOCH,
    val version: Int = 1,
    val risk: String? = null,
    /** Set on cards from Claude's PermissionRequest or Elicitation hook; null on cards read from the screen. */
    val request: AttentionRequest? = null,
    /** "live", "message" or "notResumable"; null from older daemons. Read it with [responseMode]. */
    val responseCapability: String? = null,
    /** The plan an ExitPlanMode card asks to approve, as Markdown. */
    val planMarkdown: String? = null,
    /** Set on the card the daemon raises when a chat session fails (kind "error", the session exited). Null otherwise. */
    val failure: ChatFailure? = null,
    /** A Showcase page to look at before answering (`readPage`). Null on most cards and from older computers. */
    val pageID: String? = null,
    val pageTitle: String? = null,
) {
    /** A value this build doesn't know reads as [AttentionResponse.MESSAGE]. Null when the daemon sent none. */
    val responseMode: AttentionResponse? get() = responseCapability?.let {
        when (it) { "live" -> AttentionResponse.LIVE; "notResumable" -> AttentionResponse.NOT_RESUMABLE; else -> AttentionResponse.MESSAGE }
    }
    val isPermission: Boolean get() = kind == "permission"
    val asksOwner: Boolean get() = kind == "permission" || kind == "question"
    /** A card that marks a failed chat session. Its options are retry, terminal and dismiss ([ChatFailure]). */
    val isFailure: Boolean get() = failure != null
    val isLowRisk: Boolean get() = risk == "low"

    // The same rules as `Attention.denyOption` / `allowOption` in Models.swift: a wrong pick answers a
    // permission the opposite way, so when nothing is clearly a deny (or allow) the answer is null.
    val denyOption: AttentionOption? get() {
        if (!isPermission) return null
        if (options.any { it.role != null }) return options.firstOrNull { it.optionRole == OptionRole.DENY }
        val denyIDs = setOf("no", "deny", "reject")
        return options.firstOrNull { !it.isPrimary && (it.id.lowercase() in denyIDs || it.keystrokes == "\u001b") }
    }

    val allowOption: AttentionOption? get() {
        if (!isPermission) return null
        if (options.any { it.role != null }) return options.firstOrNull { it.optionRole == OptionRole.ALLOW }
        return options.firstOrNull { it.isPrimary }
    }

    /** True when choosing `option` grants something; unknown options count as allowing. */
    fun isAllowing(option: AttentionOption): Boolean {
        if (!isPermission) return false
        option.optionRole?.let { return it != OptionRole.DENY }
        return option.id != denyOption?.id
    }
}

/** What a hook-driven card asks about (AttentionRequest in Models.swift). Every field is optional. */
@Serializable
data class AttentionRequest(
    /** "Bash", "Edit", "WebFetch", "mcp__github__create_issue", "AskUserQuestion"; null for an MCP form. */
    val tool: String? = null,
    val command: String? = null,
    val path: String? = null,
    /** Edit or Write preview: lines start with "-" or "+", cut at 60 lines with a last "… N more lines". */
    val diff: String? = null,
    val url: String? = null,
    val domain: String? = null,
    /** The subagent that asked; null for the main agent. */
    val agentID: String? = null,
    val agentType: String? = null,
    val promptID: String? = null,
    /** Question card: options toggle, the option with id "done" submits. */
    val multiSelect: Boolean? = null,
    /** MCP elicitation: the server asking. */
    val mcpServer: String? = null,
    /** The agent's own short description of the call: the card's headline. Always shown with the command. */
    val summary: String? = null,
    /** What the agent said right before asking. */
    val reason: String? = null,
    /** The exact rule "Always allow" saves. Null when there is none or the computer couldn't name it. */
    val alwaysRule: String? = null,
    /** The call deletes or overwrites something for good: Deny is the main button. */
    val destructive: Boolean? = null,
)

enum class DeliveryState { SENDING, DELIVERED, NOT_DELIVERED }

/** What became of a message sent with `message` (MessageDelivery in SessionSignals.swift). */
@Serializable
data class MessageDelivery(
    val id: String,
    val sessionID: String = "",
    val state: String = "sending",
    val text: String = "",
    val sentAt: Instant = Instant.EPOCH,
    val updatedAt: Instant = Instant.EPOCH,
    val promptID: String? = null,
    val reason: String? = null,
) {
    /** A state this build doesn't know reads as sending. */
    val deliveryState: DeliveryState get() = when (state) {
        "delivered" -> DeliveryState.DELIVERED
        "notDelivered" -> DeliveryState.NOT_DELIVERED
        else -> DeliveryState.SENDING
    }
}

/** A main-agent turn starting (UserPromptSubmit) or ending (Stop, or StopFailure with `failed`). */
@Serializable
data class TurnMarker(
    val sessionID: String = "",
    val kind: String = "start",
    val at: Instant = Instant.EPOCH,
    val promptID: String? = null,
    val failed: Boolean? = null,
) {
    val isEnd: Boolean get() = kind == "end"
}

/** A desktop notification an agent raised (OSC 9 or OSC 777). */
@Serializable
data class AgentNotification(val sessionID: String = "", val title: String? = null, val body: String = "", val at: Instant = Instant.EPOCH)

/**
 * Why a chat session failed (`ChatFailure` in Models.swift). [kind] is one of the constants below; a kind
 * this build doesn't know shows as a plain failure card.
 */
@Serializable
data class ChatFailure(
    val kind: String = "",
    /** The account a login failure belongs to. One card covers every session waiting on it. */
    val accountID: String? = null,
    /** The end of the agent's error output, or how many agents are waiting. */
    val detail: String? = null,
) {
    companion object {
        const val AUTH = "auth"
        const val MODEL = "model"
        const val START_FAILED = "startFailed"
        const val CRASHED = "crashed"
        val KINDS = listOf(AUTH, MODEL, START_FAILED, CRASHED)
        /** Option ids on a failure card, answered with [Command.Answer]. */
        const val RETRY_OPTION = "retry"
        const val TERMINAL_OPTION = "terminal"
        const val DISMISS_OPTION = "dismiss"
    }
}

@Serializable
data class ModelChoice(val id: String, val label: String = "")

@Serializable
data class HarnessInfo(
    val id: String,
    val displayName: String = "",
    val glyph: String = "",
    val colorHex: String = "#808080",
    val installed: Boolean = false,
    val installedVersion: String? = null,
    val supportsAccounts: Boolean = false,
    val models: List<ModelChoice>? = null,
    val effortLevels: List<String>? = null,
    /** Chat driver kind: claudePipe, codexStdio, acp or piRPC. Null: terminal only, or an older daemon. */
    val chatDriver: String? = null,
    /** New sessions of this harness start in chat. Null from older daemons. */
    val startsInChat: Boolean? = null,
    /** It can be a project's coordinator. Null from older daemons: only Claude Code can. */
    val canCoordinate: Boolean? = null,
) {
    val coordinates: Boolean get() = canCoordinate ?: (id == "claude")
}

/** The agents offered for a coordinator, default first (CoordinatorHarness.choices in Swift). */
fun coordinatorChoices(harnesses: List<HarnessInfo>): List<HarnessInfo> {
    val order = listOf("claude", "codex", "opencode2", "pi")
    return harnesses.filter { it.installed && it.coordinates }.sortedBy { h -> order.indexOf(h.id).let { if (it < 0) order.size else it } }
}

@Serializable
data class SpawnRequest(
    val harnessID: String = "",
    val title: String = "",
    val prompt: String = "",
    val taskID: String? = null,
    val useWorktree: Boolean = true,
    val accountID: String? = null,
    val model: String? = null,
    val effort: String? = null,
)

@Serializable
data class Proposal(
    val id: String,
    val projectID: String = "",
    val sessionID: String? = null,
    val kind: String = "notice",
    val title: String = "",
    val body: String = "",
    val tasks: List<String> = emptyList(),
    val spawn: List<SpawnRequest> = emptyList(),
    val path: String? = null,
    val diff: String? = null,
    val state: String = "open",
    val createdAt: Instant = Instant.EPOCH,
) {
    val isOpen: Boolean get() = state == "open"
    /** Starting agents and creating tasks are approved with one tap; shipping or an instruction edit asks first. */
    val approvesWithOneTap: Boolean get() = kind == "idea" || kind == "notice"
}

@Serializable
data class Subagent(
    val id: String,
    val sessionID: String = "",
    val title: String = "",
    val kind: String? = null,
    val state: String = "running",
    val startedAt: Instant = Instant.EPOCH,
    val endedAt: Instant? = null,
    val depth: Int = 1,
    val parentID: String? = null,
    val activity: String? = null,
    val toolCount: Int = 0,
    val hasTranscript: Boolean = true,
)

@Serializable
data class TaskCheck(val state: String, val note: String? = null, val problems: List<String> = emptyList())

@Serializable
data class BoardTask(val id: String, val number: Int, val title: String, val note: String? = null,
                     val verification: TaskCheck? = null)

@Serializable
data class FullState(
    val projects: List<Project> = emptyList(),
    val accounts: List<Account> = emptyList(),
    val sessions: List<Session> = emptyList(),
    val attention: List<Attention> = emptyList(),
    val harnesses: List<HarnessInfo> = emptyList(),
    val proposals: List<Proposal>? = null,
    val subagents: Map<String, List<Subagent>>? = null,
    /** Messages still sending, and those settled in the last 10 minutes. */
    val deliveries: List<MessageDelivery>? = null,
    /** What the computer is. Computers from before many-computer pairing leave it out (a Mac). */
    val host: HostInfo? = null,
    /** Build computers and recent remote jobs. Null from computers without remote builds. */
    val buildHosts: List<BuildHostState>? = null,
    val remoteJobs: List<RemoteJob>? = null,
    val tasks: List<BoardTask>? = null,
    /** When a page was last saved to the Showcase. */
    val latestPageAt: Instant? = null,
)

/** `HostInfo` (Wire.swift): the computer that sends the state. `os` is "mac", "windows" or "linux". */
@Serializable
data class HostInfo(
    val os: String = "mac",
    val osVersion: String? = null,
    val name: String = "",
    val arch: String? = null,
)

@Serializable
data class NewSessionRequest(
    val projectID: String,
    val harnessID: String,
    val accountID: String? = null,
    val title: String? = null,
    val initialPrompt: String? = null,
    val tools: List<String> = emptyList(),
    val useWorktree: Boolean = false,
    /** Null is a worker; "coordinator" starts the project's coordinator. */
    val role: String? = null,
    val model: String? = null,
    val effort: String? = null,
    /** True chat, false terminal, null lets the daemon decide. The phones leave it null. */
    val chatMode: Boolean? = null,
)

/** Reply payload of `listFolders`: folders inside the Mac user's home (ProjectFolders.swift). */
@Serializable
data class FolderListing(
    val path: String? = null,
    val parent: String? = null,
    val folders: List<FolderEntry> = emptyList(),
    val shortcuts: List<FolderEntry> = emptyList(),
)

@Serializable
data class FolderEntry(val name: String = "", val path: String = "", val projectID: String? = null, val kind: String? = null)

/**
 * Which logins a harness may use (SubscriptionPolicy.swift, checked 2026-10-29). The phone greys out an
 * account the Mac would refuse, with the same reason.
 */
object SubscriptionPolicy {
    private class Rule(val provider: String, val auth: String, val harnesses: Set<String>, val reason: String)
    private val rules = listOf(
        Rule("anthropic", "subscription", setOf("claude"), "Anthropic doesn't permit Claude Pro, Max or Team logins outside Claude Code."),
        Rule("openai", "subscription", setOf("codex", "opencode", "opencode2", "pi"), "OpenAI allows ChatGPT sign-in only in Codex, OpenCode and Pi. Not confirmed as allowed by OpenAI's terms elsewhere."),
        Rule("google", "subscription", setOf("agy"), "Google allows AI Pro, Ultra and Code Assist logins only in Antigravity."),
        Rule("github", "subscription", setOf("opencode", "opencode2"), "Not confirmed as allowed by GitHub's terms. Copilot officially supports OpenCode."),
        Rule("cursor", "subscription", setOf("cursor-agent"), "Cursor plans are for Cursor's own agent only."),
        Rule("opencode", "subscription", setOf("opencode", "opencode2"), "OpenCode Zen and Go are for OpenCode."),
        Rule("anthropic", "apiKey", setOf("claude", "opencode", "opencode2", "pi"), "This harness doesn't use Anthropic API keys."),
        Rule("openai", "apiKey", setOf("codex", "opencode", "opencode2", "pi"), "This harness doesn't use OpenAI API keys."),
        Rule("google", "apiKey", setOf("opencode", "opencode2", "pi"), "This harness doesn't use Gemini or Vertex API keys."),
        Rule("opencode", "apiKey", setOf("opencode", "opencode2"), "OpenCode Zen keys work in OpenCode only."),
        Rule("cursor", "apiKey", setOf("cursor-agent"), "Cursor keys work in Cursor's own agent only."),
    )
    private val known = setOf("anthropic", "openai", "google", "github", "cursor", "opencode")
    private val names = mapOf("anthropic" to "Anthropic", "openai" to "OpenAI", "google" to "Google", "github" to "GitHub",
        "cursor" to "Cursor", "opencode" to "OpenCode", "other" to "Other")

    fun inferred(harness: String): Pair<String, String> = when (harness) {
        "claude" -> "anthropic" to "subscription"
        "codex", "pi" -> "openai" to "subscription"
        "agy" -> "google" to "subscription"
        "opencode", "opencode2" -> "opencode" to "subscription"
        "cursor-agent" -> "cursor" to "subscription"
        else -> "other" to "apiKey"
    }

    fun provider(a: Account): String = a.provider?.takeIf { it in known || it == "other" } ?: inferred(a.harnessID).first
    fun auth(a: Account): String = a.auth?.takeIf { it == "subscription" || it == "apiKey" } ?: inferred(a.harnessID).second
    fun providerName(a: Account) = names[provider(a)] ?: "Other"
    fun authName(a: Account) = if (auth(a) == "subscription") "Subscription" else "API key"

    private fun current(h: String) = if (h == "opencode") "opencode2" else h

    /** Why the Mac would refuse this account for `harness`, or null when it may run it. */
    fun refusal(a: Account, harness: String): String? {
        if (current(a.harnessID) != current(harness)) return "This account belongs to another harness. Each harness keeps its own login."
        val p = provider(a); val au = auth(a)
        if (p == "other") return null
        val rule = rules.firstOrNull { it.provider == p && it.auth == au }
        if (rule != null && harness in rule.harnesses) return null
        return rule?.reason ?: "Not confirmed as allowed by ${names[p]}'s terms."
    }
}

@Serializable
data class FilePreview(
    val path: String = "",
    val kind: String = "text",
    val mediaType: String = "",
    val text: String? = null,
    val data: String? = null,
    val truncated: Boolean? = null,
) {
    companion object {
        /** `file`: any other document, picture or archive, sent as base64 [data] for the phone to open elsewhere. */
        const val KIND_FILE = "file"
    }
}

/** One file an agent made or changed (`listAgentFiles`); open it with `readFile`. [kind] is how a preview shows it, null when unknown. */
@Serializable
data class AgentFile(
    val path: String,
    val size: Long = 0,
    val modified: Instant = Instant.EPOCH,
    val kind: String? = null,
    val written: Boolean? = null,
)

/**
 * A page an agent saved for the owner (`listPages`), shown as one item of the Showcase; the computer keeps the
 * copy. Open it with `readPage`. The fields after [agentTitle] come from computers with [DaemonFeature.SHOWCASE].
 */
@Serializable
data class SavedPage(
    val id: String,
    val title: String = "",
    val path: String = "",
    val kind: String = "html",
    val size: Long = 0,
    val createdAt: Instant = Instant.EPOCH,
    val updatedAt: Instant = Instant.EPOCH,
    val projectID: String? = null,
    val projectName: String? = null,
    val agentTitle: String? = null,
    /** plan, overview, preview, screenshots or report. A value this build doesn't know reads as a plain page. */
    val type: String? = null,
    /** One line about it, from the agent. */
    val summary: String? = null,
    /** Rises by one each time the content changes. Null from older computers. */
    val version: Int? = null,
    /** Every kept version, newest first, the current one included. Null when there is only one. */
    val versions: List<Version>? = null,
    val sessionID: String? = null,
) {
    @Serializable
    data class Version(val number: Int, val at: Instant = Instant.EPOCH, val size: Long = 0)

    /** "Plan", "Screenshots". Null for a plain page or a type this build doesn't know. */
    val typeName: String? get() = type?.takeIf { it in TYPES }?.replaceFirstChar { it.uppercase() }

    /** The type this build knows, else null. */
    val knownType: String? get() = type?.takeIf { it in TYPES }

    /** The version number, 1 from computers that send none. */
    val currentVersion: Int get() = version ?: 1

    /** `joiner-page://<id>`: opens the page on any client. */
    val link: String get() = "$LINK_SCHEME://$id"

    companion object {
        /** What the list is called, in every place the phone says it. */
        const val COLLECTION = "Showcase"
        const val LINK_SCHEME = "joiner-page"
        val TYPES = listOf("plan", "overview", "preview", "screenshots", "report")

        /** The page a `joiner-page://<id>` link names. Ids are letters, digits and hyphens, at most 64. */
        fun idFromLink(link: String): String? {
            val prefix = "$LINK_SCHEME://"
            if (!link.startsWith(prefix, ignoreCase = true)) return null
            val id = link.substring(prefix.length).takeWhile { it != '/' && it != '?' && it != '#' }
            if (id.isEmpty() || id.length > 64 || !id.all { it.code < 128 && (it.isLetterOrDigit() || it == '-') }) return null
            return id
        }
    }
}
