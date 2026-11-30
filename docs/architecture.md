# Architecture

JoinerCode is three programs built from one Swift package, plus the phone apps that talk to them.

```
JoinerCode.app (SwiftUI, AppKit)       joinerd (login agent)              phones
  Ghostty terminals        ◀─ unix ─▶  PTYs, sessions, hooks,  ◀─ Noise ─▶  iOS, Android
  projects, board, builds              MCP tools, resources,   Tailscale
                                       phone gateway, SQLite
             ▲                               ▲
             └──── joiner (CLI): attach, hook, mcp, ls ────┘
```

Targets: macOS 26 or later on Apple silicon, Swift 6 with strict concurrency. SwiftUI for the chrome, AppKit
for windows, terminal host views and anything on the hot path. The app spawns arbitrary processes, so it
isn't sandboxed and isn't meant for the Mac App Store.

Performance budgets, measured by `scripts/perf.sh`:

- cold launch to first frame under 250 ms
- switching tabs or projects within one frame
- idle with 10 live agents: no CPU use, the app under 150 MB, the daemon under 40 MB
- hidden terminals cost no GPU time
- no polling: everything is event driven (kqueue, dispatch sources, sockets, FSEvents)

## Processes

**joinerd** owns every agent process, so agents survive the app quitting, crashing or updating, and the
phones work with the app closed. It is registered with `SMAppService` as a login agent and holds:

- one PTY per agent session (`posix_spawn` and `openpty`) with an output ring buffer
- the session state machine and the SQLite store
- the hook socket that agent hooks report to
- the MCP tool server
- resource monitoring and admission control
- the phone gateway

**JoinerCode.app** is a view. It renders only from `ClientStore`, a client mirror of the daemon's state,
and each visible terminal is a Ghostty surface whose command is `joiner attach <session-id>`. The shim
connects to the daemon socket, replays a snapshot and then pipes bytes both ways.

**joiner** is the CLI: `attach`, `hook <event>` (called by agent hooks, forwards JSON to the daemon),
`mcp` (a stdio bridge to the daemon's tools), and `ls`, `new` and `send` for scripting.

## Wire protocol

`Sources/JoinerProtocol` defines every model, command and event once, as Codable types. The Mac app
speaks it to the daemon over a unix socket, and the iPhone and Android apps speak it over the phone link.
`JoinerProtocol` and `JoinerCore` compile for macOS, iOS and watchOS, so they avoid AppKit, `Process` and
PTYs. `Tests/Fixtures/wire.tsv` holds encoded samples written by the Swift side; the Android tests read the
same file, which keeps the Kotlin types in step.

Core models:

```
Account   id, harness, label, configDir, color, usage windows
Project   id, name, kind (iOS, Android, web, mac, mixed), rootPath, color,
          default account per harness, attached tools
Session   id, project, harness, account, title, cwd, worktree, state,
          last message, metrics, started/updated, pid
Attention id, session, kind (permission, question, idle, error, limit),
          payload, created, resolved by (mac, phone, agent)
```

Attention items carry versions, so answering the same prompt from the Mac and a phone at once is safe.

## Terminal

The Mac app embeds Ghostty's core (GhosttyKit) through the Swift wrapper from
[libghostty-spm](https://github.com/Lakr233/libghostty-spm), kept in `Vendor/libghostty-spm`. The engine is
built from an upstream Ghostty release tag plus libghostty-spm's patch stack (host-managed IO, so a surface
can be fed by `joiner attach`). `scripts/build-ghosttykit.sh` builds it and `scripts/update-ghostty.sh`
moves to a newer tag once the terminal tests pass. The xcframework is ignored by git; the patches, the
wrapper and the `ENGINE` pin are tracked.

`JoinerTerminal` wraps the embedding API. `GhosttyEmbeddingTests` checks the wrapper's assumptions on every
engine update.

Memory rules: surfaces that aren't on screen stop rendering, surfaces unseen for a while are destroyed and
rebuilt from the daemon's buffer on focus, and GUI scrollback is capped while the full history stays in the
daemon. The app reads the user's Ghostty config so fonts and themes match.

## Harnesses

Each agent CLI is described by a manifest (`Sources/JoinerHarness`): how to launch it, how to keep accounts
apart, how to read its status, how to inject MCP config, and how to check for and install updates.
Built-in manifests cover Claude Code, Codex, OpenCode, Antigravity, Pi and a plain shell.

Status comes from the best source each agent offers:

- **Claude Code:** the terminal status escape sequence it emits, plus hooks injected per session with
  `--settings` (never touching the user's global settings) for prompts, tool calls and metrics.
- **OpenCode:** its `/event` stream.
- **Pi:** its RPC mode.
- **Others:** heuristics on the terminal output (quiet output plus a prompt or menu on screen means the
  agent is waiting).

Answering a prompt from the app, a notification or a phone sends keystrokes to the PTY, the same path a
person would use, so it can't drift from the real TUI.

Accounts: each account gets its own config folder, so several logins of the same agent can run at once.
New agents can go to the account with the most headroom in its current usage window.

## Resource control

Safety doesn't depend on agents behaving well. There are three layers:

1. **Agents can see the machine.** The `system_status` tool returns RAM, memory pressure, swap, CPU,
   thermal state, free disk, booted devices with their holders, running and queued heavy jobs, and a
   verdict with reasons.
2. **The daemon gates heavy work.** A pre-tool hook sends each shell command to the daemon, which
   recognizes builds, tests, Gradle, ffmpeg, simulator and emulator boots and similar jobs. The command
   waits for a slot in the build pool, sized from measured memory, and the slot is freed when it ends.
   Simulators and emulators need a device lease. Builds can also run on other Macs over ssh
   ([compute-hosts.md](compute-hosts.md)).
3. **Admission control.** Under memory pressure or below the disk floor, new agents queue with a visible
   reason instead of starting.

iOS simulators boot in a slim mode by default, with the services a project needs kept on, which cuts their
memory use to about a third.

## Tools for agents (MCP)

The daemon runs one MCP server. Each session reaches it through `joiner mcp` with a per-session token, so
every call knows which agent and project it comes from. Tool groups:

- **system:** status, waiting for resources, the build slot, device leases
- **ios, android, mobile:** simulators, emulators, physical devices, UI driving by accessibility tree,
  screenshots, logs
- **xcode:** builds and tests with structured diagnostics
- **appstore:** App Store Connect and Google Play listings and uploads
- **browser:** a browser the agent drives, shown in the app's browser panel, with a Take over button
- **coordination:** the task board, file claims, messages between agents, proposals

## Coordination

The daemon keeps a board per project: tasks with dependencies and assignees, file claims that expire,
messages between agents and proposals that need the user's approval. A pre-tool hook denies an edit to a
file another live agent has claimed and names the owner.

Messages reach agents without polling: mid-turn through the next hook's added context, and between turns by
typing into the agent's terminal or its own API. They are labeled as coming from another agent and never
count as the user's approval.

A project can have a coordinator: an agent that can't edit files, plans the work as board tasks, starts
worker agents for them, and is woken by daemon events (a task done, blocked or failing checks). Spawning
agents and creating tasks become proposals unless the user turns on auto-approve for the project.

Agents can work in their own git worktree and branch. The app shows each agent's changes, pull request and
checks (through `gh`).

## Phones

- **Transport:** the daemon embeds a Tailscale node (TailscaleKit) and listens on port 7651 on the tailnet
  and on loopback, only after a pairing offer or once a phone is paired. The iPhone app embeds Tailscale
  as well; the Android app uses the Tailscale app.
- **Pairing:** the Mac shows a QR code with its public key and a one-time secret. The phone completes a
  Noise IK handshake, both sides show six digits, and the user confirms on the Mac. Keys stay in the
  Keychain (iOS) or Android Keystore.
- **Pushes:** iOS notifications go through APNs with the user's own key. The payload is sealed for the
  phone and opened by the notification service extension. Android gets notifications over the live link.
- **Apps:** a SwiftUI iPhone app with widgets, and a Kotlin and Jetpack Compose Android app. Both show
  projects, agents, an inbox of prompts, terminals, and can start new agents.

## Security

- The daemon socket is mode 0600 in Application Support and checks the peer's credentials on connect.
- MCP tokens are per session and revoked when the session ends.
- No credentials in logs or the database. Agent logins stay in each tool's own storage.
- Phone traffic is end-to-end encrypted between the phone and the Mac.

## Repository layout

```
Package.swift            Swift package: libraries, joinerd, joiner
project.yml              XcodeGen spec for the Mac and iOS apps
App/                     Mac app target
Apps/iOS/                iPhone app, notification extension, widgets
Apps/Android/            Android app (Gradle)
Sources/                 Swift targets (see the README for the list)
Tests/                   unit and integration tests, shared wire fixtures
Config/                  signing settings (local overrides are ignored by git)
Resources/Fonts/         bundled terminal fonts (OFL)
Vendor/                  Ghostty wrapper and pins for prebuilt engines
scripts/                 build, test, engine and lock scripts
docs/                    this file, build Mac contract, release steps, iOS install
```
