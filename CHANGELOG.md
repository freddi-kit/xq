# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.3.0] - 2026-12-09

### Changed
- The MCP tools `take` and `give` work by job number, since several agents may share one `xq mcp` (subagents of one
  Claude Code session share it and its parent process). `take` has a new argument `job`: keep waiting for that turn,
  or get it back; a turn of another process is refused. Without `job`, `take` returns the turn of the same process
  with the same `label`, and otherwise queues a new one, never a turn with another label. Without a `label` either,
  a second `take` is refused while the first turn is queued or held, since the default label tells no agent apart.
  `give` needs `job`.
- A turn taken with the MCP tool `take` no longer holds everything under the agent's process. An `xq run` is inside
  it only when started with `XQ_JOB_ID` set to the turn's number (`XQ_JOB_ID=12 xq run -- xcodebuild ...`); a plain
  `xq run` from the agent waits in the queue, and says which agent turns are held above it. `XQ_JOB_ID` naming a
  turn taken with `xq take` works the same way.
- The MCP tool `sim_take` waits for a simulator someone else has, like `take` waits for a turn: up to `wait` seconds
  per call (0 to 600, default 60). If it is still not free, the answer is not an error: it has `"taken": false` and
  who has the simulator, and the agent calls `sim_take` again to keep waiting. A borrowed simulator's answer has
  `"taken": true`. A simulator in `neverUse` is still refused at once.

### Fixed
- While one agent held an MCP turn, another agent of the same Claude Code session got that turn from `take` (and
  gave it back with `give`), its `xq run` jumped the queue as if inside the turn, its `xcodebuild` run without xq was
  not counted as running outside xq, and the CPU of the whole session was counted as the turn's. In the state file,
  such a take has `agentTake: true`, and the `xq run` processes inside it are listed in `inside`; a dead one is
  cleaned up.

## [0.2.0] - 2026-12-09

### Added
- `xq take` and `xq give`: wait in the same queue as `xq run`, then hold a turn (one slot, and the `--sim`
  simulators, booted) without running a command, for work `xq run` cannot wrap: building, testing and running an
  app in Xcode, Xcode's MCP tools, or several commands in a row. The turn ends with `xq give`, when its owner exits
  (`--owner`, default the shell that ran `xq take`), or after `--minutes` (default `leaseMinutes`). While it is held,
  an `xq run` under the owner starts at once with the take's `XQ_JOB_ID` and simulators, and an `xcodebuild` there is
  not counted again as running outside xq.
- The MCP tools `take` and `give`, for agents that build, test or run through Xcode's MCP tools. The turn belongs to
  the agent's process, and `take` waits at most `wait` seconds per call while the server keeps the place in the
  queue. The server's instructions tell agents to take a turn before such work.
- `xq status` and the menu show a take as a turn taken without a command, with the time left. In the MCP JSON, a
  take has `"take": true` and `until`. The history records a take that hit its time limit as `ran out of time`.
- `xq guide` and the MCP tool `guide`: how an agent works through xq (xq run, take and give around work in Xcode,
  simulators, the rules of a shared queue), for any agent, matching the installed version. The MCP server's
  instructions point to it.
- A small Claude Code plugin in this repository (`/plugin install xq --marketplace freddi-kit/xq`): it connects
  `xq mcp` and adds the skill `use-xq`, which reads the guide before building, testing or using a simulator.
- `xq cancel`, the MCP tool `cancel` and the menu's Stop take a take back without sending a signal to its owner
  (`xq cancel --kill` never kills anything for a take).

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
