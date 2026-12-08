# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Fixed
- `xq cancel` (and the menu's Stop and the MCP tool `cancel`) checks that the job's `xq run` is still alive before
  it sends a signal. If that process is gone, or its pid now belongs to a newer process, nothing is signalled and the
  job is removed from the queue. `xq cancel --kill` checks the same before it kills anything.

## [0.1.2] - 2026-12-09

### Added
- The MCP tool `status` shows the version of the `xq mcp` server. A server that started before xq was reinstalled
  (it runs for a whole agent session) says so in every answer and asks to be restarted, since it may still answer
  with the old rules.

### Changed
- An admit (`xq admit`, the MCP tool `admit`, the menu) is refused while one of the job's simulators is lent to
  someone else, instead of being recorded while the job keeps waiting. The menu hides Admit for such a job.

### Fixed
- `xq run --help` and `xq run -h` show the help instead of queueing a job named `--help`, and an unknown option
  before the command (a typo such as `--lable`) is an error instead of the command. After `--`, options still go to
  the command.
- `xq-menu` builds with Xcode 26 again (`State` was ambiguous between SwiftUI and XQCore).

## [0.1.1] - 2026-12-09

### Added
- `exclusiveDerivedData` setting (default `true`, as in 0.1.0). Set it to `false` to let test jobs share a
  DerivedData folder with each other: `xcodebuild` runs whose only actions are `test` and `test-without-building`,
  and other commands run with `--sim`. Builds still get the folder to themselves.

## [0.1.0] - 2026-12-09

First public release.

### Added
- `xq run`: one first-come, first-served queue for `xcodebuild` and other heavy commands. It also waits for
  `xcodebuild` runs started outside xq.
- Parallel jobs when the Mac has room. Policies decide whether one more job fits. Built in: `cores` and `sims`.
- JavaScript policies with a `decide(ctx)` function. Bundled: `recommended`, `eager` and `one-at-a-time`, plus
  examples (`sims-and-cpu`, `daytime`).
- `xq mcp`, an MCP server over stdio for coding agents (`claude mcp add xq -- xq mcp`). Its tools show the queue
  (`status`, `explain`, `history`), steer it (`admit`, `hold`, `release`, `front`, `cancel`), lend simulators
  (`sim_list`, `sim_take`, `sim_give`) and switch policies and config files.
- `xq admit`, `xq hold` and `xq release`, and the built-in `agent` policy: beyond `slots`, a job starts only once an
  agent or a person admits it (`agentTimeoutSeconds` lets the `cores` rule decide after a while).
- Simulator leases (`--sim`, `xq sim take` and `xq sim give`). A simulator is booted when it is borrowed and shut
  down when it sits idle.
- DerivedData-aware scheduling. Jobs that build get their DerivedData folder to themselves. `test-without-building`
  jobs may share one.
- Xcode selection with `--xcode`, `XQ_XCODE`, `DEVELOPER_DIR`, `xcode-select` or the newest installed Xcode.
- Settings in `~/.xq`, and per-project settings in a `.xq/` folder you commit with the project.
- `xq-menu`, a menu bar app that shows the queue, jobs and simulators, and switches policies and configs.
- Logging to Apple's unified logging. `xq log` shows it.
- `install.sh` and `uninstall.sh`. `./install.sh --login` starts the menu bar app at login.
