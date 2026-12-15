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
  <img src="docs/images/menu-light.png" width="400" alt="The xq menu bar app showing machine load, the Policy, Sims and Config choosers, two running jobs (MyApp UI tests, Widgets UI tests), under Waiting the job Sketchbook archive with Admit and Cancel and #7 Sketchbook screenshots waiting for the simulator iPhone 17e, two free booted simulators with Shut down buttons, recent history, and the Settings and Quit buttons">
  <img src="docs/images/menu-dark.png" width="400" alt="The same menu in dark mode: two running jobs, a waiting job and a simulator wait, free simulators with Shut down buttons, recent history, and the Settings and Quit buttons">
</p>

- **`xq`** is a command-line tool: wait for a turn, borrow simulators, see what is going on.
- **`xq-menu`** is a menu bar app: the same status at a glance, plus a way to stop jobs, reorder the queue and switch policies.
  Its **Settings** button lists the config in use, key by key ([Configuration](docs/configuration.md#seeing-the-config-in-use)).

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
- **Simulator leases.** A job borrows the simulators its `xcodebuild -destination` names, or the ones given with
  `xq run --sim "iPhone 17e"`, and `xq sim take` borrows one by hand. Each simulator is lent to one job at a time and
  booted if needed. Borrowing one by hand waits in that simulator's own line, not behind builds. Simulators nobody
  has borrowed shut down after a few minutes.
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

- With Homebrew (the prebuilt binaries): a Mac with Apple silicon and macOS 14 or later
- From source (any Mac, Intel too): macOS 14 or later to run, and Xcode 26 or later (Swift 6.2), on a macOS that
  runs Xcode 26, to build
- Xcode with simulators, for the simulator features

## Install

```sh
brew install freddi-kit/xq/xq           # xq and xq-menu, from the tap freddi-kit/homebrew-xq
brew services start freddi-kit/xq/xq    # start the menu bar app now and at login
```

The formula installs the prebuilt binaries attached to each [GitHub release](https://github.com/freddi-kit/xq/releases)
(from 0.5.0) as a bottle, so no compiler is needed, and the bundled policy scripts into Homebrew's
`share/xq/policies`. They are built for Apple silicon only and need macOS 14 or later. On an Intel Mac, build from
source (below).

Always give the full name `freddi-kit/xq/xq`: homebrew-core has an unrelated tool also named `xq` (an XML and HTML
formatter), and a plain `brew install xq` or `brew services start xq` means that one. The two install the same
command, so only one of them can be installed at a time.

`brew services stop freddi-kit/xq/xq` stops the menu bar app, and keeps it from starting at login.

To update:

```sh
brew upgrade freddi-kit/xq/xq
brew services restart freddi-kit/xq/xq  # the menu bar app
```

Then restart the `xq mcp` server in your agent (in Claude Code, `/mcp` or a new session). A server that started
before the update says so in every answer and asks to be restarted. Jobs that are already running keep working.

To remove xq:

```sh
brew services stop freddi-kit/xq/xq
brew uninstall freddi-kit/xq/xq
```

Your settings in `~/.xq/` and the queue's state in `~/Library/Application Support/xq/` are kept.

### From source

On an Intel Mac, or to work on xq itself, build it from a checkout:

```sh
git clone https://github.com/freddi-kit/xq.git && cd xq
./install.sh            # builds in release mode and copies xq and xq-menu to ~/.local/bin
./install.sh --login    # the same, and starts the menu bar app at login
```

The bundled policy scripts go to `~/.local/share/xq/policies`. Make sure `~/.local/bin` is on your `PATH`, or set
`PREFIX` to install into `$PREFIX/bin` and `$PREFIX/share/xq`. `PREFIX` must be a folder you can write to. Run
`git pull` and `./install.sh` again to update (it restarts the menu bar app it started), then restart the `xq mcp`
server in your agent, as above; jobs that are already running keep working.

Use one copy of xq, not both: two would fight over the menu bar and the `PATH`. `./install.sh` refuses to run while
xq is installed with Homebrew, and says how to update it (`brew upgrade freddi-kit/xq/xq`) or remove it first
(`brew services stop freddi-kit/xq/xq; brew uninstall freddi-kit/xq/xq`).

Remove what `./install.sh` installed with `./uninstall.sh` (with the same `PREFIX`, if you installed with one). It
leaves a Homebrew xq alone, and says when one is still there. Your settings in `~/.xq/` and the queue's state in
`~/Library/Application Support/xq/` are kept. To switch to Homebrew, run `./uninstall.sh`, then the Homebrew steps
above.

## Quick start

```sh
# Wait for a turn, then run (with nice 10)
xq run --label "MyApp build" -- xcodebuild -scheme MyApp build

# Borrows the simulator that -destination names for the length of the job
xq run --label "MyApp UI tests" -- \
  xcodebuild -scheme MyApp -destination "platform=iOS Simulator,name=iPhone 17e" test

# A script: name its simulators with --sim (the command gets XQ_SIM_UDID / XQ_SIM_UDIDS)
xq run --sim "iPhone 17e" --label "MyApp UI tests" -- scripts/uitest.sh "iPhone 17e"

xq sim take "iPhone 17e"   # borrow a simulator by hand: prints its UDID (and its number, say #13, on stderr)
xq sim give 13             # return it by that number, or by its name

xq status     # what is running, waiting and borrowed (same as the menu bar)
xq wait       # block until everything is done
```

Nested calls are fine. An `xq run` inside another `xq run` starts at once (also when a script cleared
`XQ_JOB_ID`, for example with `env -i`), so a script can use xq for its own steps and still be run through xq
itself. xq never makes a process wait for the job or turn it runs inside, or for a simulator loan that is already
yours (taken by this shell or a process above it, or named by `XQ_JOB_ID`): `xq run`, `xq sim take` and
`xq take --sim` use such a simulator as it is (`note simHeld`), and `xq take` or `xq wait` inside a job fails at once
and says why (see
[Nothing waits for itself](docs/how-it-works.md#nothing-waits-for-itself)).

## Commands

| Command | What it does |
|---|---|
| `xq run [options] -- <command>` | Wait for a turn, then run the command. Options: `--label`, `--sim <simulator>` (repeatable, or `all`), `--no-auto-sim`, `--xcode <path or version>`, `--front`, `--solo`, `--cores`, `--mem`, `--no-nice`, `--no-boot` |
| `xq take [--label L] [--sim <simulator>] [--minutes M] [--owner PID] [--no-boot] [--no-wait]` | Wait for a turn and hold it, and the simulators (`--sim all` for every one, none booted), without a command. Prints the job number (see [below](#working-in-xcode)). `--no-wait` fails at once if the turn cannot start now |
| `xq give [N] [--force]` | Give back your own turn taken with `xq take` (default: the one held by this shell). `--force` for someone else's |
| `xq guide` | How an agent (or you) should work through xq, in Markdown; the MCP tool `guide` returns the same |
| `xq status [--json] [--fast]` (`st`) | The machine (the CPU now and over the last minute), running jobs, everything that waits (jobs, then waits to borrow a simulator: `Waiting: 2 (1 job, 1 simulator)`), simulators, recent jobs. A job that uses a simulator loan shows it on its line (`iPhone 17e (uses loan #10)`), so the two count as one (see [What runs and what waits](docs/how-it-works.md#what-runs-and-what-waits-one-count)). Answers within a few seconds however busy the Mac is (see [A status on a very busy Mac](docs/how-it-works.md#a-status-on-a-very-busy-mac)). `--fast` skips the CPU sample, `simctl` and the policy script, and shows the last list of simulators. `--json` writes the same as one JSON object with stable field names, for scripts (see [Machine-readable status](docs/how-it-works.md#machine-readable-status-xq-status---json)) |
| `xq wait [N]` | Wait until everything is done, including `xcodebuild` outside xq (simulator loans, and waits to borrow a simulator, do not count), or until job, turn or simulator wait or loan N ends. Inside a job or a turn, give the number of another job (it fails at once otherwise) |
| `xq wait --admit [--cursor C] [--follow] [--owner PID \| --all] [--timeout S]` | Under the `agent` policy: wait until something of yours waits for an admit, something ends while it does, or something of yours starts, ends or leaves the queue; prints one line per item and change (see [Knowing what waits for an admit](docs/policies.md#knowing-what-waits-for-an-admit)) |
| `xq cancel N [--kill]` | Stop a running job or withdraw a waiting one (only your own, please). A turn is taken back without a signal |
| `xq front N` | Move a waiting job to the front of the queue |
| `xq admit N [--reason R]` | Let a waiting job start without the room check (see [Admit and hold](docs/policies.md#admit-and-hold)) |
| `xq hold N --reason R` | Keep a waiting job waiting, with a reason, until `xq admit` or `xq release` |
| `xq release N` | Clear an admit or a hold |
| `xq sim list [--json]` | All simulators and who has them |
| `xq sim take <simulator> [--label L] [--minutes M] [--owner PID] [--no-boot] [--no-wait]` | Borrow a simulator by hand (recording, manual testing). Waits in the simulator's own line (`--no-wait` fails instead), then prints the UDID, and its number on stderr |
| `xq sim give <number or simulator> [--force]` | Return one you borrowed, or withdraw your wait for one, by the number `xq sim take` printed or by the simulator (`--force` for one a job or someone else holds or waits for) |
| `xq sim idle` / `xq sim tidy [--yes]` | Shut down unused simulators now |
| `xq history [N] [--json]` | Finished jobs, how long they took, their CPU and memory, and the policy that let them in |
| `xq xcode` | Which Xcode xq would use and why |
| `xq policy [list \| use <name> [--project] \| check [name]]` | List, choose and try policies |
| `xq config [show \| list \| use <name> \| new <name> \| init \| path]` | Show and switch config files. `init` makes a project's `.xq/` folder |
| `xq log [-f] [--last 10m] [--category <name>]` | xq's own log, from unified logging (see [Debugging](docs/how-it-works.md#debugging)) |
| `xq mcp` | An MCP server over stdio, for coding agents (see [below](#use-with-claude-code-and-other-agents)) |

Run `xq help <command>` for every option.

A `<simulator>` is found the same way everywhere, in the MCP tools too: by name (the newest OS wins if several share
it), by UDID, or by the first characters of a UDID (at least 4, naming only one simulator), such as the 8 that
`xq status` shows. `xq run --sim`, `xq take --sim` and the MCP tool `take` also accept `all`: every simulator but
those in `neverUse`, none booted. Jobs, turns and simulator waits share one counter of numbers. A command that needs a job and is
given another number says what that number is, for example
`#13 is shots, waiting for the simulator iPhone 17e, not a job (withdraw it with xq sim give 13 or sim_give)`. The
other way round, `xq sim give 14` (or `sim_give`, `sim_take`) with a job's number says
`#14 MyApp tests is a job, not a simulator loan: its simulators are returned when it ends (to stop it: xq cancel 14, or the MCP tool cancel)`,
and nothing is done to it. Where a number is first shown, xq says which command takes it: `xq run` ends its first
waiting line and its `starting` line with `(stop with: xq cancel 14)`, `xq sim take` its first waiting line with
`(withdraw with: xq sim give 13)`, and `xq status` and `xq sim list` add `give back with xq sim give 13` to a loan.

### Simulators for a job

A job borrows the simulators it uses, so that no other job or person uses them at the same time. Without `--sim`,
`xq run` reads them from xcodebuild's `-destination`: `id=<UDID>`, or `name=` (with `OS=`, or the newest OS). Each
`-destination` borrows one. Generic destinations (`generic/platform=iOS Simulator`), macOS and devices borrow
nothing. When xq cannot tell, it borrows none and prints a note on stderr:

```
[xq] #12 MyApp UI tests: note simUnknown: uitest.sh is not xcodebuild, so xq cannot tell which simulators it uses and borrows none. If it uses one, run it with --sim "<name or UDID>" (or --sim all); --no-auto-sim hides this note
```

That happens for a script or fastlane, for `xcodebuild test` without `-destination`, and for a `-destination` that
names no simulator of this Mac. Then give the simulators with `--sim` (repeatable), or `--sim all` for a job that may
use any of them (all but `neverUse`, none booted). `--sim` always wins over `-destination`, and `--no-auto-sim` turns
the reading, the check while the job runs (below) and the note off.

xq also watches a job while it runs. When an `xcodebuild -destination` or a `simctl` command under it names a
simulator the job did not borrow, a free one is borrowed then, for the rest of the job (`note simFound`), so a script
run without `--sim` still gets its simulator once its `xcodebuild` starts. One lent to someone else cannot be taken
back from a running job: both use it, and xq says so (`note simConflict`, and `sim conflict` on the menu card).
Borrowing before the start is still better, since a running job cannot wait for a simulator. `--no-auto-sim` turns
this check off.

A simulator that is already yours is used as it is, not borrowed again, and the command still gets it in
`XQ_SIM_UDID`: one that this shell or a process above it took with `xq sim take` (with or without `--owner`), or a
loan whose number `XQ_JOB_ID` names (the only way to use an agent's `sim_take` loan). A simulator lent to someone
else, from `-destination` or `--sim`, makes the job wait for it (`note simLent`, which says how to run inside the
loan or give it back if it is yours).

Every note has the shape `[xq] #N <label>: note <kind>: <text>`, where `#N` is the job, or the turn it runs inside,
and `xq status` prints the same `note <kind>: <text>` under the job. The kinds are `simUnknown`, `simHeld`,
`simLent`, `simNeverLent`, `simNotTaken`, `simFound` and `simConflict`, so scripts and agents can look for them.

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

A typical UI test script builds once, then runs the tests on several simulators. Each test job borrows the
simulator its `-destination` names, and boots it if needed:

```zsh
XQ=$(command -v xq || echo "$HOME/.local/bin/xq")

"$XQ" run --label "MyApp build for testing" -- \
  xcodebuild -scheme MyApp -derivedDataPath build/dd build-for-testing

for sim in "iPhone 17e" "iPad Pro 11-inch (M5)"; do
  "$XQ" run --label "MyApp UI tests $sim" -- \
    xcodebuild -scheme MyApp -derivedDataPath build/dd \
      -destination "platform=iOS Simulator,name=$sim" test-without-building &
done
wait
```

The two `test-without-building` jobs share `build/dd`. They run side by side if the policy says the Mac has room,
and one after the other if it does not.

If the script also boots or reshapes a simulator outside `xq run`, borrow it first. `xq sim take` waits in the
simulator's own line until it is yours (`--no-wait` fails at once instead), and with `--owner $$` the lease ends
when the script exits, even if it is killed. A job started from the script then uses that simulator as it is,
without borrowing it again:

```zsh
udid=$("$XQ" sim take "iPhone 17e" --owner $$ --label "MyApp UI tests")
xcrun simctl ui "$udid" appearance dark
"$XQ" run --label "MyApp UI tests" -- \
  xcodebuild -scheme MyApp -derivedDataPath build/dd \
    -destination "platform=iOS Simulator,id=$udid" test-without-building
```

The `xq run` says
`note simHeld: iPhone 17e is already yours (lent to #10 MyApp UI tests), so the job uses it as it is`. `xq status`
and the menu bar show the loan with the job (`iPhone 17e (uses loan #10)`) and count the two as one test run. A job the
script queues does not wait behind someone else's job that waits for the script's simulator, as long as it does not
use that simulator itself.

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
commands in a row need only one turn. So does an `xq run` started elsewhere with `XQ_JOB_ID` set to the take's
number. `Ctrl-C` while `xq take` waits withdraws it. `xq give N` gives back only your own turn, one held by this shell
or a process above it, or one still waiting that was started from this shell; someone else's needs `--force`. An
`xq take` inside a job or a turn fails at once, since the work already has a turn. A simulator that this shell
already borrowed with `xq sim take` is used by the turn as it is, not borrowed again. See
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

The server runs for the whole agent session. After you update xq (`brew upgrade freddi-kit/xq/xq`, or `./install.sh`
from source), restart it (in Claude Code, `/mcp` or a new session). Until then it says in every answer that xq was
updated and asks to be restarted.

For Claude Code there is also a small plugin in this repository, which connects `xq mcp` and adds a skill
(`use-xq`) that reads the guide when the agent is about to build, test or use a simulator. Install xq first (the
plugin starts the `xq` on your `PATH`), then: `/plugin install xq --marketplace freddi-kit/xq`. If you also added
the server yourself, yours is used and the plugin's copy is skipped; the tool names differ (`mcp__xq__<tool>` and
`mcp__plugin_xq_xq__<tool>`), which matters for permission rules.

The agent then has these tools:

| Tool | What it does |
|---|---|
| `status` | The same as `xq status`, as text and as JSON (the object of `xq status --json`, as structured content): the machine, running and waiting jobs and why the first one waits, waits to borrow a simulator (`simulatorWaits`), how many run and wait (`counts`), programs outside xq, simulators, recent jobs. What gave no answer in time is named in `late`; `fast` is `xq status --fast`. Under the `agent` policy, it starts with what waits for an admit (JSON: `waitingForAdmit`) |
| `wait_for_admit` | Under the `agent` policy, wait (up to `wait` seconds) until something of the agent's waits for an admit, something ends while it does, or something of the agent's starts, ends or leaves the queue; the same as `xq wait --admit` |
| `explain` | Why a job waits: the rule that stops it, what the policy and the built-in rule say, and the full `ctx` |
| `history` | Finished jobs |
| `admit`, `hold`, `release` | Let a job past the room check, keep it waiting with a reason, or undo either |
| `guide` | How to work through xq (the same as `xq guide`) |
| `take`, `give` | Hold a turn without a command, for building, testing and running through Xcode (Xcode's MCP tools), and give it back |
| `front`, `cancel` | Move a waiting job to the front, or stop a job (`SIGTERM`, like `xq cancel`; a turn is taken back without a signal) |
| `sim_limit` | See `maxBootedSimulators`, the most simulators booted at once; under the `agent` policy, set it |
| `sim_list`, `sim_take`, `sim_give` | List, borrow and return simulators, by number like `take` and `give`. `sim_take` waits up to `wait` seconds in the simulator's line and keeps the place between calls. Booting a shut-down one beyond `slots` asks the policy, like one more job (see [Booting a simulator for a loan](docs/policies.md#booting-a-simulator-for-a-loan)) |
| `policy_list`, `policy_use`, `config_list`, `config_use` | See and switch the policy and the config file, for everyone |

An agent that builds or tests through Xcode's MCP tools (`BuildProject`, `RunAllTests`, `RunProject` and the like)
never starts `xcodebuild`, so it calls `take` first and `give` when done. The turn ends when the agent's process
exits. Several agents may share that process and its `xq mcp` (subagents in Claude Code do), so a turn is known by
its job number: `take` returns it, `give` needs it, and a shell command runs inside the turn only with `XQ_JOB_ID` set
to it (`XQ_JOB_ID=12 xq run -- xcodebuild ...`). A plain `xq run` from the agent waits in the queue like any other job.

With the built-in **`agent` policy**, every job beyond `slots` waits until the agent (or you, with `xq admit`)
admits it. That agent may be the one that started the job, so an agent should run `xq run` in the background, not
in a call that blocks it, to be able to check `status` and `admit` it (`xq guide` says so). xq does not decide when
to admit; it tells the agent what waits for an admit and what changed. The agent calls `wait_for_admit` (or runs
`xq wait --admit`), which returns when something of the agent's starts or stops waiting for an admit, when a job
ends or a simulator is given back while something waits, or when a job, turn or simulator wait of the agent's starts,
is lent its simulator, ends or leaves the queue (whether or not it ever waited for an admit); the agent reads `explain` and `status`, then admits, holds, or waits again
with the cursor from the answer. `xq status`, the MCP tool `status` and the menu bar (**Needs an admit**) show what
waits for an admit too. Set `agentTimeoutSeconds` to let the `cores` rule decide when no answer comes. See
[Knowing what waits for an admit](docs/policies.md#knowing-what-waits-for-an-admit) and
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
| `agent` | built-in | An agent (the MCP tool `admit`) or a person (`xq admit`) admits each job, and each simulator to boot for a loan, beyond `slots` |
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
