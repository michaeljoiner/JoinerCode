# Contributing to JoinerCode

Thanks for helping. Bug reports, fixes and small focused features are all welcome. For anything large,
open an issue first so we can agree on the approach before you write the code.

## Setup

Follow [Building](README.md#building) in the README. You need macOS 26 or later on Apple silicon, Xcode 27
and XcodeGen. Copy `Config/Signing.example.xcconfig` to `Config/Signing.local.xcconfig` if you build the
iOS app or want a stable signature for the Mac app.

`docs/architecture.md` explains how the daemon, the app, the CLI and the phone apps fit together.

## Building and testing

- Build one target while you work: `swift build --target JoinerSystem` (or the target you changed).
- Run the full suite with `scripts/test.sh` before you open a pull request. The daemon's socket tests
  have to run serially, and the script handles that.
- Build the app with `scripts/build-app.sh` and check UI changes in the running app. For UI work without
  a daemon, start it with `--demo` (see [Demo mode](README.md#demo-mode)).
- Builds, test runs and simulators use a lot of memory. If more than one of them can run on your Mac at
  the same time (for example when agents are working in the repo), wrap each in
  `scripts/with-build-lock.sh <command>` so only one heavy job runs at once. `scripts/test.sh` takes the
  lock itself.
- iOS simulators and Android emulators are expensive. Boot one only when you need it and shut it down when
  you're done.

## Code guidelines

- Swift 6 with strict concurrency. Leave no warnings behind.
- `JoinerProtocol` and `JoinerCore` also compile for iOS and watchOS: no AppKit, no `Process`, no PTYs or
  other macOS-only APIs in them.
- `JoinerProtocol` is the wire format shared with the iPhone and Android apps. Keep changes to it small and
  backward compatible, and update `Tests/Fixtures/wire.tsv` when the wire changes
  (`Tests/Fixtures/README.md` explains how). The Android tests read the same file.
- `Sources/JoinerCore/ClientStore.swift` and `Package.swift` affect every target, so keep changes there
  small and explain them in the pull request.
- No force unwraps on data from outside the process (files, sockets, agent output).
- Ask in an issue before adding a third-party dependency.
- Efficiency matters: no polling where an event source exists, no timers while idle, `@Observable` rather
  than Combine, value types for models.
- Android code follows the existing Kotlin and Compose style in `Apps/Android`.

## Where things live

| Folder | What it holds |
| --- | --- |
| `Sources/JoinerProtocol` | Wire models, commands and events |
| `Sources/JoinerCore` | `ClientStore` and transports |
| `Sources/JoinerDaemonKit`, `Sources/joinerd` | The daemon: PTYs, sessions, hooks, persistence, socket server |
| `Sources/joiner` | The CLI: `attach`, `hook`, `mcp`, `ls` |
| `Sources/JoinerSystem` | Resource monitor, admission control, device leases, build lock |
| `Sources/JoinerHarness` | Agent manifests, accounts, hook injection, version checks and updates |
| `Sources/JoinerAppDev` | simctl, adb, xcodebuild, build Macs, App Store Connect, slim simulators |
| `Sources/JoinerMCP` | The MCP server agents use |
| `Sources/JoinerTerminal` | The Ghostty terminal surface |
| `Sources/JoinerMacUI`, `App/` | The Mac app |
| `Apps/iOS`, `Apps/Android` | The phone apps |

## Secrets

Never commit team IDs, bundle prefixes of your own, keys, keystores or service files. Signing goes in
`Config/Signing.local.xcconfig` and Android release signing in `Apps/Android/keystore.properties`; git
ignores both. Screenshots in issues and pull requests should come from demo mode or a test project, not
your own projects and accounts.

## Pull requests

- One topic per pull request, with a short description of what changed and how you tested it.
- Include a screenshot for visible UI changes.
- User-facing text should be plain and direct.
- By contributing you agree that your work is released under the [MIT license](LICENSE).

## Reporting bugs

Use the bug report template. Include the macOS version, the JoinerCode commit, the agent CLI and version
involved, and steps to reproduce. Security problems go through [SECURITY.md](SECURITY.md), not public
issues.
