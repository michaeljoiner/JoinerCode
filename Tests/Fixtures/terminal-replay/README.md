# Terminal replay corpus

`corpus.json` holds PTY bytes and the screen they should leave behind. Every client that rebuilds a terminal screen from the daemon's byte stream should run it, so a redraw, resize or Unicode bug shows up as the same failing case on each platform.

## Format

```json
{
  "version": 1,
  "about": "...",
  "cases": [
    {
      "name": "group.what-it-checks",
      "about": "One sentence on the behavior.",
      "source": "synthetic",
      "cols": 24, "rows": 4,
      "skip": { "android": "Why, and when to remove the skip." },
      "steps": [
        { "feed": "text and \u001b escapes" },
        { "feed": ["one read", "the next read"] },
        { "resize": { "cols": 30, "rows": 6 } },
        { "expect": { "lines": ["row 0", "row 1"], "cursor": [1, 5] } }
      ]
    }
  ]
}
```

Rules, which `ReplayCorpusTests.corpusIsWellFormed` enforces:

- Each step has exactly one of `feed`, `resize` or `expect`. Every case has at least one `expect`.
- `feed` is a string or a list of strings. A list keeps a recording's read boundaries.
- `expect.lines` lists the visible rows from the top, with no trailing spaces. Trailing blank rows may be left out.
- `cursor` is `[row, column]`, zero based. The Mac harness doesn't check it, because `VTScreenModel` has no cursor accessor. A case that depends on width or cursor position should also write a marker at an absolute position.
- Sizes stay within 10 to 1000 columns and 4 to 1000 rows, which is what the phones accept from the Mac's size report.
- `skip` keys are `mac`, `ios`, `android` or `windows`. The value says why the case is skipped and when to remove the skip. A skip records a known bug. It's not a way to make a test pass.
- Names are unique. Use `source` to say whether a case is synthetic or trimmed from a real recording, and which agent and version it came from.

## Runners

| Platform | Engine | Test | Status |
|---|---|---|---|
| Mac | `VTScreenModel` (libghostty-vt), `Sources/JoinerDaemonKit/GhosttyVTScreen.swift` | `Tests/JoinerDaemonKitTests/ReplayCorpusTests.swift`: fed whole, fed byte by byte, and repainted from `attachSnapshot()` | Written |
| Android | `TerminalEngine.kt` | `Apps/Android/app/src/test/java/com/joinercode/android/ReplayCorpusTest.kt` | Not written yet |
| iPhone and iPad | SwiftTerm in `Apps/iOS/Terminal/TerminalPane.swift` | none yet | Not written yet |
| Windows | `jc-term` (alacritty_terminal) | `Apps/Windows/crates/jc-term/tests/replay_corpus.rs` | Not written yet. Windows is paused |

Mac:

```sh
scripts/with-build-lock.sh xcrun swift test --no-parallel --filter ReplayCorpusTests
```

## Adding a runner

1. Load `corpus.json` from the repo with a path relative to the test file. Don't copy it.
2. For each case without a skip for your platform, start a terminal of `cols` by `rows`. Feed each chunk, apply each resize, and at each `expect` compare the visible rows after trimming trailing spaces and trailing blank rows.
3. Compare strings scalar by scalar. Swift's `==` treats "e" plus U+0301 as equal to "é", and other languages don't.
4. Run every case twice: once with each chunk as one read, and once one byte at a time, so escape sequences and UTF-8 characters get split at every point.
5. Check `cursor` if your engine exposes it.

## Adding a case

Keep cases small, with the narrowest size that shows the behavior. Prefer trimmed real recordings from Claude, Codex and Antigravity for prompts and menus, and set `source` to say where they came from. When a case fails on one platform, fix the engine or add a `skip` with the reason. Don't change the expectation to match a single engine.
