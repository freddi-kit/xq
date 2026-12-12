# Contributing

Thanks for your interest in xq! Bug reports, ideas and pull requests are welcome.

## Building and testing

```sh
swift build                # debug build of xq and xq-menu
swift test                 # unit tests (Swift Testing)
./install.sh               # release build, installed into ~/.local/bin
```

`./install.sh` refuses to run while xq is installed with Homebrew, since two copies would fight over the menu bar and
the `PATH`. Remove that one first (`brew services stop freddi-kit/xq/xq; brew uninstall freddi-kit/xq/xq`), or try the
debug build from `.build/debug/` with `XQ_HOME` set (below).

Requirements: Xcode 26 or later (Swift 6.2), on a macOS that runs Xcode 26. The built tools run on macOS 14 or later.

CI (`.github/workflows/ci.yml`) runs `swift build` and `swift test` with `--enable-code-coverage` on GitHub's
standard `macos-26` runner for every pull request and every push to `main`, then `python3 scripts/coverage.py --min 93`.
When a release is published, `.github/workflows/release.yml` builds the Apple
silicon binaries on the same runner and attaches `xq-<version>-macos-arm64.tar.gz` and its `.sha256` to the release.
The tag must match `XQVersion.current` in `Sources/XQCore/Version.swift`. Run the workflow by hand to get the same
archive as an artifact without touching a release.

**Don't test against your real queue.** Other terminals and agents on your Mac use the state in
`~/Library/Application Support/xq/` and the settings in `~/.xq/`. Point `XQ_HOME` at a scratch folder when you try
things by hand. It then holds both the state and the settings. A project's `.xq/` folder at or above the current
folder still applies.

```sh
export XQ_HOME=$(mktemp -d)
.build/debug/xq run --label demo -- sleep 30 &
.build/debug/xq status
.build/debug/xq-menu --render menu.png            # draw the menu for this state into an image
.build/debug/xq-menu --render-settings settings.png # draw the Settings window for this config
.build/debug/xq log -f                             # watch what xq does
```

A build from a checkout uses the package's `policies/` folder as its bundled policies, so you can edit them in place.

## Debugging

xq logs to Apple's unified logging, subsystem `io.github.freddi-kit.xq`. Use `xq log` (`-f` to follow,
`--category` for one category) or Console.app. Debug entries are only recorded while someone streams them, or after
the `sudo log config` command in `xq help log`. See [Debugging](docs/how-it-works.md#debugging).

The unit tests log to `io.github.freddi-kit.xq.tests`, so their fake jobs never show up in `xq log`.

## Tests

```sh
swift test                                 # 237 tests in 43 suites, about 40 s
swift test --enable-code-coverage
scripts/coverage.py                        # line coverage per target and per file, as a Markdown table
scripts/coverage.py --min 93               # also fail (exit 1) when the total is below 93 %
```

The coverage counts `Sources/XQCore` and `Sources/xq`. `Sources/XQMenu` is not linked into the tests, so it is left
out. CI fails when the total drops below 93 %, and puts the table in the job summary.

**Tests never touch the real state or a real simulator.** Other terminals and agents on the Mac use them. Every
test uses a scratch `XQ_HOME` and fake simulators:

- Tests of XQCore that need the state file run inside `Store.$home.withValue(folder)`, which points the state and
  the settings at a scratch folder for that task only (like `XQ_HOME`, but without changing other tests).
- Tests of the command line (`CLIQueueTests`, `CLIConfigTests`, `CLITakeTests`, `CLISimTests`, `CLIRunTests`) use
  `CLI` (`Tests/XQCoreTests/CLIHarness.swift`). It runs the built `xq` as a child process, as a person or a script
  does, in a new scratch `XQ_HOME` with a fake simulators file, and without any `XQ_` variable from the environment.
  Every child (an xq, a shell, a sleep) starts through `Background` (`CLIBackground.swift`), on swift-subprocess as
  xq runs commands: its output goes to files, and its end is awaited with Swift concurrency, without holding a
  thread. Foundation's `Process` is used only by the tests that talk to `xq mcp` over stdin and stdout.
- `XQ_FAKE_SIMULATORS` names a JSON file shaped like the output of `xcrun simctl list devices available -j`. While
  it is set, xq lists the simulators in that file, and booting or shutting one down only changes that simulator's
  `state` in the file. `simctl` never runs. The file is locked (`<file>.lock`), since several xq processes may use
  it at once. Only debug builds (`swift build`, `swift test`) read it: the code is inside `#if DEBUG`, so release
  builds ignore it. It is not a user setting, so it is documented only here.
- `XQ_REMINDER_SECONDS`, in debug builds only, sets how often a waiting `xq run`, `xq take` or `xq sim take` repeats
  that it waits for an admit (3 minutes otherwise), so that a test does not wait that long.
- `XQ_FAKE_CPU` gives the CPU sample instead of measuring it, in debug builds only: `6.6` (cores in use), or
  `6.6,2/2` (cores in use, then efficiency cores in use over the number of efficiency cores). Every xq with it set
  adds that sample to `cpu-samples.json`, so a demo of the last minute of CPU does not depend on the real load.

## Layout

| Path | What is there |
|---|---|
| `Sources/XQCore/` | Everything that is not UI. The model and the state file (`Model`, `Store`), where settings and policy scripts are found (`Settings`), the queue rules (`Scheduler`, `Planner`), policies (`Policy`), admit, hold, front, cancel and manual leases (`Control`), the MCP server of `xq mcp` and its tools (`MCPServer`), the process table (`Procs`), machine measurements (`Resources`), simulators (`Sims`), Xcode selection (`Xcode`), what `xq status` shows (`Snapshot`) and its JSON (`StatusReport`), and the loggers (`Log`) |
| `Sources/xq/` | The command-line tool, one file per group of subcommands (swift-argument-parser) |
| `Sources/XQMenu/` | The SwiftUI menu bar app |
| `Tests/XQCoreTests/` | Tests for XQCore, and for the `xq` command through `CLI` (`CLIHarness.swift`) |
| `policies/` | Bundled policy scripts (installed to `share/xq/policies` next to `bin`, by Homebrew or by `install.sh`) |
| `docs/` | User documentation |

## Guidelines

- **Keep the state file compatible.** Running `xq run` processes may be an older build. When you add a field,
  decode it with `decodeIfPresent` and give it a default, so old and new versions can share the file.
- **Change the state only inside `Store.update`.** It holds the lock.
- **Keep the menu bar app light.** No work every second. Do heavy work only while the menu is open.
- **Avoid machine-specific rules in the core.** Put them in a policy script or a config key.
- **No `print`.** In the command-line tool, a command's result (what scripts read) goes through `output()`, and
  messages for the person go through `say()` and `fail()` (stderr, also logged). For debugging, log with the
  loggers in `Log` (`Log.queue`, `Log.sims` and so on) at a fitting level, not with `print`. Use `debug` for
  anything that happens every few seconds.
- **English** for all output, UI and comments. Write short, plain sentences.
- Swift 6 language mode with strict concurrency; no warnings.
- Add or update tests for any change to scheduling, cleanup or policies, and update `docs/` and `CHANGELOG.md`.

## Pull requests

1. Fork and create a branch.
2. Make sure `swift build` and `swift test` pass.
3. Describe the problem and how you checked the fix. For menu changes, attach a `--render` image (light and dark).

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).
