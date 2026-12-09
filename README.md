# xq

**A build queue and simulator lender for one Mac shared by many projects, terminals and coding agents.**

> [!CAUTION]
> **xq is experimental.** It is provided "as is", without warranty of any kind. Use it at your own risk: the authors
> take no responsibility for any damage or loss that comes from using it.

When several projects, scripts or AI coding sessions run `xcodebuild` on the same Mac at once, they fight over CPU,
memory, DerivedData and simulators: UI tests time out, builds crawl, and two runs boot the same simulator. xq puts
them in line. It runs heavy commands one after another, or several side by side when the machine has room. It lends
each simulator to one job at a time and shuts down the ones nobody uses.

<p align="center">
  <img src="docs/images/menu-light.png" width="400" alt="The xq menu bar app showing two running jobs, one waiting job, machine load and recent history">
  <img src="docs/images/menu-dark.png" width="400" alt="The same menu in dark mode">
</p>

- **`xq`** is a command-line tool: wait for a turn, borrow simulators, see what is going on.
- **`xq-menu`** is a menu bar app: the same status at a glance, plus a way to stop jobs, reorder the queue and switch policies.

## Features

- **A queue across everything.** Every `xq run` lines up in one first-come, first-served queue shared by all
  terminals and projects. It also waits for `xcodebuild` processes started outside xq.
- **Runs in parallel when it is safe.** A *policy* decides whether one more job fits, based on memory, memory
  pressure, heat and the CPU used by builds and simulators. Use the built-in policies or write your own in a few
  lines of JavaScript.
- **Agents can steer it.** `xq mcp` is an MCP server. Claude Code and other coding agents can see the queue, explain
  why a job waits, admit or hold jobs, and borrow simulators. With the `agent` policy, an agent decides which job
  starts next.
- **Turns for work outside `xq run`.** `xq take` (or the MCP tool `take`) waits in the same queue and holds a turn
  without a command, for building and testing in Xcode, Xcode's MCP tools, or several commands in a row.
- **Simulator leases.** `xq run --sim "iPhone 17e"` or `xq sim take` lends a simulator to one job at a time and boots it
  if needed. Simulators nobody has borrowed shut down after a few minutes.
- **Project-aware.** Jobs that would write the same DerivedData never overlap. Already-built tests
  (`test-without-building`) can share it. With `exclusiveDerivedData: false`, other test jobs can share it too (see
  [Configuration](docs/configuration.md#queue)).
- **Picks the Xcode.** It uses `--xcode`, `XQ_XCODE`, `DEVELOPER_DIR`, `xcode-select` or the newest installed Xcode,
  and passes it on as `DEVELOPER_DIR`.
- **Settings per project.** Commit a `.xq/` folder with your project to share its config and policy scripts with
  everyone who works on it.
- **Crash-safe.** State is a small JSON file guarded by a file lock. If an `xq run` is killed, the next xq call
  cleans up after it.
- **Light.** No daemon. The menu bar app refreshes rarely while closed and uses well under 1% CPU.

## Requirements

- macOS 14 or later, to run
- Xcode 26 or later (Swift 6.2), and a macOS that runs Xcode 26, to build
- Xcode with simulators, for the simulator features

## Install

```sh
git clone https://github.com/freddi-kit/xq.git && cd xq
./install.sh            # builds in release mode and copies xq and xq-menu to ~/.local/bin
./install.sh --login    # the same, and starts the menu bar app at login
```

The bundled policy scripts go to `~/.local/share/xq/policies`. Make sure `~/.local/bin` is on your `PATH`, or set
`PREFIX` to install into `$PREFIX/bin` and `$PREFIX/share/xq`. `PREFIX` must be a folder you can write to. For
example, if you use Homebrew's prefix, run `PREFIX=/opt/homebrew ./install.sh`. Run `./install.sh` again to update;
jobs that are already running keep working.

Remove everything with `./uninstall.sh` (with the same `PREFIX`, if you installed with one). Your settings in
`~/.xq/` and the queue's state in `~/Library/Application Support/xq/` are kept.

## Quick start

```sh
# Wait for a turn, then run (with nice 10)
xq run --label "MyApp build" -- xcodebuild -scheme MyApp build

# Borrow simulators for the length of the job (the command gets XQ_SIM_UDID / XQ_SIM_UDIDS)
xq run --sim "iPhone 17e" --label "MyApp UI tests" -- \
  xcodebuild -scheme MyApp -destination "platform=iOS Simulator,name=iPhone 17e" test

xq status     # what is running, waiting and borrowed (same as the menu bar)
xq wait       # block until everything is done
```

Nested calls are fine. An `xq run` inside another `xq run` starts at once, so a script can use xq for its own steps
and still be run through xq itself.

## Commands

| Command | What it does |
|---|---|
| `xq run [options] -- <command>` | Wait for a turn, then run the command. Options: `--label`, `--sim <name or UDID>` (repeatable), `--xcode <path or version>`, `--front`, `--solo`, `--cores`, `--mem`, `--no-nice`, `--no-boot` |
| `xq take [--label L] [--sim <name or UDID>] [--minutes M] [--owner PID] [--no-boot]` | Wait for a turn and hold it, and the simulators, without a command. Prints the job number (see [below](#working-in-xcode)) |
| `xq give [N]` | Give back a turn taken with `xq take` (default: the one held by this shell) |
| `xq guide` | How an agent (or you) should work through xq, in Markdown; the MCP tool `guide` returns the same |
| `xq status` (`st`) | Running and waiting jobs, the machine, simulators, recent jobs |
| `xq wait [--job N]` | Wait until everything (or job N) is done, including `xcodebuild` outside xq |
| `xq cancel N [--kill]` | Stop a running job or withdraw a waiting one (only your own, please) |
| `xq front N` | Move a waiting job to the front of the queue |
| `xq admit N [--reason R]` | Let a waiting job start without the room check (see [Admit and hold](docs/policies.md#admit-and-hold)) |
| `xq hold N --reason R` | Keep a waiting job waiting, with a reason, until `xq admit` or `xq release` |
| `xq release N` | Clear an admit or a hold |
| `xq sim list` | All simulators and who has them |
| `xq sim take <sim> [--minutes M] [--wait] [--owner PID]` | Borrow a simulator by hand (recording, manual testing). Prints the UDID |
| `xq sim give <sim>` | Return it |
| `xq sim idle` / `xq sim tidy [--yes]` | Shut down unused simulators now |
| `xq history [N]` | Finished jobs, how long they took, their CPU and memory, and the policy that let them in |
| `xq xcode` | Which Xcode xq would use and why |
| `xq policy [list \| use <name> [--project] \| check [name]]` | List, choose and try policies |
| `xq config [show \| list \| use <name> \| new <name> \| init \| path]` | Show and switch config files. `init` makes a project's `.xq/` folder |
| `xq log [-f] [--last 10m] [--category <name>]` | xq's own log, from unified logging (see [Debugging](docs/how-it-works.md#debugging)) |
| `xq mcp` | An MCP server over stdio, for coding agents (see [below](#use-with-claude-code-and-other-agents)) |

Run `xq help <command>` for every option.

### Environment variables

| Variable | Effect |
|---|---|
| `XQ_HOME` | One folder for both state and your settings, for experiments (default: state in `~/Library/Application Support/xq`, settings in `~/.xq`) |
| `XQ_POLICY` | Policy for this process only, e.g. `XQ_POLICY=eager xq run -- make test` |
| `XQ_CONFIG` | Config file for this process only (a name from `xq config list`, or a path) |
| `XQ_XCODE` | Xcode to use (an `.app` path or a version such as `26.2`) |

xq sets these for the command it runs: `DEVELOPER_DIR`, `XQ_JOB_ID`, `XQ_SIM_UDID` (the first borrowed simulator) and
`XQ_SIM_UDIDS` (all of them, comma-separated).

## Using xq from a test script

A typical UI test script builds once, then runs the tests on several simulators. Borrow each simulator before you
boot or reshape it. With `--owner $$` the lease ends when the script exits, even if it is killed.

```zsh
XQ=$(command -v xq || echo "$HOME/.local/bin/xq")

"$XQ" run --label "MyApp build for testing" -- \
  xcodebuild -scheme MyApp -derivedDataPath build/dd build-for-testing

for sim in "iPhone 17e" "iPad Pro 11-inch (M5)"; do
  udid=$("$XQ" sim take "$sim" --wait --owner $$ --label "MyApp UI tests $sim")
  "$XQ" run --label "MyApp UI tests $sim" -- \
    xcodebuild -scheme MyApp -derivedDataPath build/dd \
      -destination "platform=iOS Simulator,id=$udid" test-without-building &
done
wait
```

The two `test-without-building` jobs share `build/dd`. They run side by side if the policy says the Mac has room,
and one after the other if it does not.

A command's result (the status, a list, the UDID from `xq sim take`, a path) goes to stdout. Messages for you start
with `[xq]` and go to stderr, so `udid=$(xq sim take "iPhone 17e")` gets only the UDID.

## Working in Xcode

Xcode builds, tests and runs apps inside Xcode.app, without `xcodebuild`, so `xq run` cannot wrap that work, and the
queue does not see it. `xq take` waits for a turn like `xq run`, then holds one slot and the `--sim` simulators
(booted) without running anything:

```sh
xq take --label "MyApp in Xcode" --sim "iPhone 17e"   # waits, then prints the job number
# build, test and run in Xcode
xq give                                               # done: the next job may start
```

The turn ends with `xq give`, when its owner exits (by default the shell that ran `xq take`; in a script, pass
`--owner $$`), or after `--minutes` (default `leaseMinutes`). While it is held, an `xq run` from that shell starts at
once and gets the take's job number and simulators in `XQ_JOB_ID`, `XQ_SIM_UDID` and `XQ_SIM_UDIDS`, so a few
commands in a row need only one turn. So does an `xq run` started elsewhere with `XQ_JOB_ID` set to the take's number. `Ctrl-C` while `xq take` waits withdraws it. See
[Turns without a command](docs/how-it-works.md#turns-without-a-command-xq-take).

## Use with Claude Code and other agents

`xq mcp` is an [MCP](https://modelcontextprotocol.io) server over stdio, for any agent that speaks MCP. `xq guide`
(and the MCP tool `guide`) prints how an agent should work through xq: `xq run` for commands, `take` and `give` around
work in Xcode or with Xcode's MCP tools, simulators, and the rules of a shared queue. It comes with xq, so it always
matches the installed version. Point your agent at it, for example with a line in `AGENTS.md` or `CLAUDE.md`:

```
Before building or testing, read `xq guide` (or the xq MCP tool guide) and follow it.
```

To connect the server to Claude Code:

```sh
claude mcp add xq -- xq mcp
```

For Claude Code there is also a small plugin in this repository, which connects `xq mcp` and adds a skill
(`use-xq`) that reads the guide when the agent is about to build, test or use a simulator. Install xq first (the
plugin starts the `xq` on your `PATH`), then: `/plugin install xq --marketplace freddi-kit/xq`. If you also added
the server yourself, yours is used and the plugin's copy is skipped; the tool names differ (`mcp__xq__<tool>` and
`mcp__plugin_xq_xq__<tool>`), which matters for permission rules.

The agent then has these tools:

| Tool | What it does |
|---|---|
| `status` | The same as `xq status`, as text and as JSON: the machine, running and waiting jobs and why the first one waits, programs outside xq, simulators, recent jobs |
| `explain` | Why a job waits: the rule that stops it, what the policy and the built-in rule say, and the full `ctx` |
| `history` | Finished jobs |
| `admit`, `hold`, `release` | Let a job past the room check, keep it waiting with a reason, or undo either |
| `guide` | How to work through xq (the same as `xq guide`) |
| `take`, `give` | Hold a turn without a command, for building, testing and running through Xcode (Xcode's MCP tools), and give it back |
| `front`, `cancel` | Move a waiting job to the front, or stop a job (`SIGTERM`, like `xq cancel`) |
| `sim_list`, `sim_take`, `sim_give` | List, borrow and return simulators. `sim_take` waits up to `wait` seconds for one someone else has |
| `policy_list`, `policy_use`, `config_list`, `config_use` | See and switch the policy and the config file, for everyone |

An agent that builds or tests through Xcode's MCP tools (`BuildProject`, `RunAllTests`, `RunProject` and the like)
never starts `xcodebuild`, so it calls `take` first and `give` when done. The turn ends when the agent's process
exits. Several agents may share that process and its `xq mcp` (subagents in Claude Code do), so a turn is known by
its job number: `take` returns it, `give` needs it, and a shell command runs inside the turn only with `XQ_JOB_ID` set
to it (`XQ_JOB_ID=12 xq run -- xcodebuild ...`). A plain `xq run` from the agent waits in the queue like any other job.

With the built-in **`agent` policy**, every job beyond `slots` waits until the agent (or you, with `xq admit`)
admits it. Set `agentTimeoutSeconds` to let the `cores` rule decide when no answer comes. See
[Admit and hold](docs/policies.md#admit-and-hold).

The agent acts for everyone on the Mac: it can stop other people's jobs and change the policy for all of them. See
[the MCP server](docs/how-it-works.md#the-mcp-server-xq-mcp) for what that means.

## How xq decides what runs

1. **First come, first served.** Nobody overtakes the head of the queue (`xq front` and `--front` are the exceptions).
2. **`slots` jobs always run** (default 1). Programs outside xq that are on the `watch` list, such as `xcodebuild`,
   count too.
3. **Beyond that, the policy decides** whether one more fits. See [Policies](docs/policies.md). An admitted job
   (`xq admit`, or the MCP tool `admit`) skips this check.
4. **Always enforced, whatever the policy says:**
   - jobs that write the same DerivedData never overlap (see `exclusiveDerivedData` in
     [Configuration](docs/configuration.md#queue));
   - a simulator is lent to one job at a time;
   - a `--solo` job runs alone;
   - a held job (`xq hold`) waits until it is admitted or released.

`xq status` and the menu bar show why the next job is waiting. More detail is in [How it works](docs/how-it-works.md).

## Policies

| Policy | Kind | In short |
|---|---|---|
| `cores` | built-in (default) | One more job when the CPU cores used by builds and simulators leave room for it |
| `sims` | built-in | How many jobs fit is decided by memory, together with memory pressure, heat and a start-up pause. CPU is not checked |
| `recommended` | script | Memory, memory pressure, heat, a 20 s start-up pause, and a cap on the cores used by builds and simulators. **A good place to start.** |
| `eager` | script | As many as memory allows. For finding where things break |
| `one-at-a-time` | script | Never more than `slots`. The safe baseline |
| `agent` | built-in | An agent (the MCP tool `admit`) or a person (`xq admit`) admits each job beyond `slots` |
| `sims-and-cpu`, `daytime` | script | Examples to copy |

```sh
xq policy use recommended             # for you, in every project
xq policy use recommended --project   # for this project (written to its .xq/config.json)
XQ_POLICY=eager xq run -- xcodebuild -scheme MyApp test   # for one job
xq policy check eager                 # what would eager say right now, and why?
```

A policy is a JavaScript file with a `decide(ctx)` function. Put it into your project's `.xq/policies/` and commit
it, or into `~/.xq/policies/` for yourself. It then appears in `xq policy list`. The full `ctx` reference and
examples are in [docs/policies.md](docs/policies.md).

## Configuration

Settings come from two places:

- **The project's `.xq/` folder** (recommended for anything a team shares). `xq config init` makes it at the top of
  the git repository. Its `config.json` lists only the keys the project changes, and its `policies/` holds the
  project's policy scripts. Commit it like any other dot-folder.
- **Your own `~/.xq/` folder.** `config.json` is created with defaults on first run. You can keep other config files
  in `configs/<name>.json` and switch between them with `xq config use` or the menu.

The project's keys are laid over yours (`policyOptions` key by key). `xq config` prints your file, the project's,
and the result. For example, a repository with these two files:

```
MyApp/.xq/config.json        { "policy": "team" }
MyApp/.xq/policies/team.js   the team's decide(ctx) function
```

uses the `team` policy for every `xq run` inside `MyApp/`, on every Mac it is cloned to. Your own config applies
wherever a project does not say otherwise, for example:

```json
{
  "slots": 1,
  "policy": "recommended",
  "watch": ["xcodebuild"],
  "idleShutdownMinutes": 3
}
```

Every key is described in [docs/configuration.md](docs/configuration.md). The queue's state stays in
`~/Library/Application Support/xq/`.

## Debugging

xq logs what it does to Apple's unified logging (subsystem `io.github.freddi-kit.xq`). `xq log` shows the last
hour, and `xq log -f` follows new entries. See [Debugging](docs/how-it-works.md#debugging) for the categories,
Console.app, and how to keep debug entries.

## Documentation

- [How it works](docs/how-it-works.md): the queue, state files, clean-up, turns taken without a command, simulator
  leases, idle shutdown, the MCP server and debugging
- [Policies](docs/policies.md): bundled policies, the `agent` policy, admit and hold, writing your own, the `ctx`
  reference
- [Configuration](docs/configuration.md): project and user settings, every key, environment variables
- [Contributing](CONTRIBUTING.md): building, testing and the code layout
- [Changelog](CHANGELOG.md)

## License

[MIT](LICENSE)
