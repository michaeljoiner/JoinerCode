# Compute hosts (build computers)

This is the contract between a JoinerCode client (the Mac daemon today, the Windows daemon later) and a
build computer. Both clients must follow it, so a Mac and a PC that share one host queue behind each other
correctly. Swift source of record: `Sources/JoinerAppDev/BuildHosts/`. Wire types: `Sources/JoinerProtocol/BuildHosts.swift`
and `RemoteJobs.swift`.

## What a host is

A computer reachable by ssh with a key. The OS is found on first contact and saved (`os`, `shell` in
`build-hosts.json`). Supported: Mac (zsh), Linux (bash), Windows 10/11 (OpenSSH server, Windows PowerShell 5.1
or PowerShell 7, `tar.exe`). The probe reports what each host can build (xcode, swift, cargo, dotnet, msvc,
gradle, node, docker, go, java, android), and routing only sends a command where its tools exist: Xcode work
to a Mac, `dotnet` and `msbuild` to Windows, generic tools to any host that has them. `android` means
`ANDROID_HOME` or `ANDROID_SDK_ROOT` names an SDK with a `platforms` folder. A Gradle build goes only to a
host known to have both `java` and `android`.

`local.properties` is never copied: it names this computer's SDK folder. On Windows, `gradlew` in a command
runs the project's `gradlew.bat`, or the wrapper jar with `java` when there is none.

OS detection runs `uname -s`: `Darwin` is a Mac, `Linux` is Linux, `MINGW`/`MSYS`/`CYGWIN` is Windows. Windows
OpenSSH defaults to cmd.exe, where `uname` fails with an ordinary exit code, so any failure that is not ssh's own
255 is treated as Windows and confirmed by running the Windows probe. Exit 255 means unreachable.

Remote folder (`remoteRoot`): `~/JoinerBuilds` by default. Accepted: `~/x`, `/x`, and for Windows hosts also
`C:\x` or `C:/x` (letters, digits, `.`, `_`, `-`; no `..`). Each project is mirrored in `<root>/<slug>`.

## Calling a host

Every step is one ssh call with a *role* and arguments. Roles: `lock`, `run`, `prepare`, `extract`,
`finishSync`, `pull`, `clean`, `probe`.

- Mac: `/bin/zsh -c '<script>' joiner-<role> <args...>`, each word single-quoted by `ShellQuote`. Login shell
  semantics come from `zsh -lc` inside the `run` role.
- Linux: the same with `/bin/bash`. No macOS tools (caffeinate, pmset, memory_pressure).
- Windows: the command line is constant:
  `powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand <stub>`.
  The stub (first line `$ProgressPreference='SilentlyContinue'`, or Windows PowerShell wraps stderr in CLIXML)
  reads two lines from stdin, then runs the script. Line 1 is the script, base64 of UTF-8. Line 2 is the
  role followed by the arguments, each base64 of UTF-8, joined by commas. They arrive as `$JArgs`
  (`$JArgs[0]` is the role). No quoting and no length limit applies. The rest of stdin belongs to the role.
  Output goes through the raw stdout and stderr streams, UTF-8, never through the PowerShell pipeline.

Stdin after the arguments: `extract` reads a tar stream, `finishSync` the new manifest, `lock` and `run`
treat end of input as "cancel" (see below).

## Argument lists

| Role | Arguments |
|---|---|
| `lock` | root, label, host name |
| `prepare` | root, slug |
| `extract` | root, slug |
| `finishSync` | root, slug, then paths to delete |
| `run` | root, slug, subfolder (`.` for none), mode (`shell` or `argv`), then the command line, or the program and its arguments |
| `pull` | root, slug, then relative paths |
| `clean` | root |
| `probe` | root, `1` to measure mirror disk use |

## Lock

One job at a time per host, whoever started it. The lock is the directory `<root>/.joiner-lock`, created
atomically (`mkdir`; on Windows `cmd /c mkdir`). It holds three files: `pid` (the holder's process id),
`label` (what is running, shown to others) and `since` (epoch seconds). The `lock` role stays alive while the
client holds the lock: it prints the line `joiner-locked` once acquired, then waits for end of stdin and
releases. A waiting client sees `joiner remote: <host> is busy with "<label>" ...` on stderr.

A lock is stale when its `pid` is not alive, or when the process with that pid is not a `joiner-lock` process
(pid reuse). A stale lock is broken through the `.joiner-lock.break` directory, so two clients never break it
at once; an empty lock older than 30 seconds is broken the same way. The Windows liveness check is
`Get-Process -Id` plus the command line containing the marker.

## Sync

The client lists the project's files (`git ls-files` plus untracked non-ignored files, plus entries from
`.joiner/remote-sync`), refuses more than the file cap, and sends them with one of two paths.

**rsync** (Mac client, Mac or Linux host, rsync present on both): `rsync -a --files-from` into the mirror. The
host's rsync is `/usr/bin/rsync` on a Mac and `rsync` on Linux. If a Linux host has none (exit 12 or 127), the
client falls back to tar. After rsync, `finishSync` deletes files that left the list and writes the manifest.

**tar over ssh** (Windows hosts always; any host without rsync; `JOINER_REMOTE_FORCE_TAR=1` forces it):

1. `prepare` makes `<root>/<slug>/.joiner-sync`, prints the real mirror path on line 1, then the host's manifest.
2. The client stats its files (path, size, mtime seconds, lstat) and diffs them with the manifest.
   Names containing a tab, newline, carriage return or NUL are skipped with a note.
3. Changed files go as one tar stream (`tar -cf - -T <list>`, list in a temp file) into `extract`, which
   runs `tar -xf -` in the mirror (`tar.exe` on Windows).
4. `finishSync` deletes the removed paths (only files whose resolved parent is inside the mirror, never a
   directory or a link target outside) and writes the new manifest from stdin.

Manifest format: `<mirror>/.joiner-sync/manifest.tsv`, one `path<TAB>size<TAB>mtime` per line, `/` separators.
A paths-only `<mirror>/.joiner-sync/manifest` is also written, so an older client reading it only sees paths.
A manifest line with no stats means "changed". Build output inside the mirror is never touched by a sync.

## Run

`run` changes into `<mirror>/<subfolder>`, runs the command and passes its exit code through. Exit codes from
the pipeline: command's own; 255 ssh or sync failure; 124 timed out; 130 cancelled; 125 mirror folder missing;
127 program not found (argv mode).

- Mac and Linux: `shell` mode is `<zsh|bash> -lc <line>`, `argv` mode is `exec "$@"` under a login shell.
  The command runs in its own process group, and a watcher kills the group (TERM, 3 s, KILL) when stdin ends.
- Windows: `shell` mode is PowerShell (`pwsh` when installed, else `powershell`) with the line as an encoded
  command, so Windows hosts take PowerShell syntax, not cmd syntax. `argv` mode starts the program found on
  PATH directly (`.cmd` and `.bat` through `cmd /d /c`). `~/.cargo/bin` is added to PATH. Cancel kills the
  whole process tree (`taskkill /T /F`). stdout and stderr are pumped as raw bytes.

## Pull back

`pull` verifies every path exists and resolves inside the mirror, then streams one tar. The client extracts
into the project folder. A path that leaves the mirror or does not exist fails the pull (exit 3) and is
reported in the job's problems without hiding the command's own exit code.

## Probe

Prints sections, each introduced by `@@name` on its own line, ending with `@@end`. A missing `@@end` means
the answer was cut off and the host counts as unreachable.

| Section | Content |
|---|---|
| `@@home` | home folder |
| `@@lock` | `pid=`, `since=`, `label=` when a live lock exists |
| `@@os` | `mac`, `linux` or `windows`; then the version, then (Linux) the pretty name |
| `@@cpu` | `count=`, and `load1=` (POSIX) or `loadpct=` (Windows) |
| `@@mem` | `MemTotal:` and `MemAvailable:` in kB (Linux, Windows); `memory_pressure` text on a Mac |
| `@@df` | `df -k` output (POSIX) or `free_bytes=` (Windows) |
| `@@batt` | `pmset` text (Mac) or `ac=0\|1` and `pct=` |
| `@@tools` | `name=<first line of its --version output>`; a missing tool has no line |
| `@@shell` | Windows only: `pwsh` or `powershell` |
| `@@mirror` | kilobytes (POSIX) or bytes (Windows) under the root, when asked |

Health blockers (not used now): on battery, thermal warning, memory under 10 percent free, disk under 5 GB.
Xcode version differences are only warnings, and only for Mac hosts.

## Jobs and logs

A `remote_run` becomes a `RemoteJob` (`rj-xxxxxxxx`) with phases queued, syncing, running, pulling and one
end state (succeeded, failed, cancelled, timedOut). The daemon keeps the last 100 in
`<support>/remote-jobs/jobs.json` and each log in `<id>.log` (JoinerCode's own progress lines and the
command's merged output). A restart marks unfinished jobs failed. Each job keeps its last 8 lines as `tail`.

Wire: `.remoteJobUpserted` goes to every subscriber on each change. `.remoteJobOutput` goes only to
connections that sent `.watchRemoteJob(jobID, on: true)`, is never put in the gateway's replay ring and is
hidden from phones, which poll `.remoteJobLog(jobID, fromByte)` instead (chunks of at most 256 KB that never
split a UTF-8 character; `done` is true once the job ended and the chunk reaches the end).
`.cancelRemoteJob` stops a waiting or running job. Host edits, the connection test, key generation, routing
and mirror cleanup are Mac app commands.

## Routing

Per project (`Project.buildRouting`, set by `.setBuildRouting`): `local`, `offer` (default), `prefer`, `always`,
with an optional host. JoinerCode never rewrites a command; the gate replies with the exact
`joiner remote run` line.

- `local`: no offers.
- `offer`: when the slot here is busy and a host that can run the command is idle, offer it.
- `prefer`: when a fitting host is healthy and idle, send the command there even if this Mac is free.
- `always`: send it to a fitting host, which may mean waiting for its turn there.

Commands that stay local under every mode: archives, signing, notarization, simulator and device tools,
Gradle device tasks (install, connected tests), encodes and local models. A command needs a Mac when it uses Xcode or Swift on Apple platforms, and
a host that lacks the tool is not a candidate. Each (session, command) is told once; running the same command
again means "run it here".
