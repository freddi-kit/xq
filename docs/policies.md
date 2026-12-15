# Policies

A policy answers one question: **may one more job start now?** It is asked only when `slots` jobs are already
running. Up to `slots`, jobs always start.

Some rules always hold, whatever the policy says:

- jobs start in queue order;
- jobs that write the same DerivedData never overlap (two `test-without-building` jobs may, and with
  [`exclusiveDerivedData: false`](configuration.md#queue) other test jobs may too);
- a simulator is lent to one job at a time;
- a `--solo` job runs alone;
- a held job waits until it is admitted or released (see [Admit and hold](#admit-and-hold)).

An admitted job skips the policy. See [Admit and hold](#admit-and-hold).

The same question is asked before a simulator that is shut down is booted for a loan (`xq sim take`, the MCP tool
`sim_take`): see [Booting a simulator for a loan](#booting-a-simulator-for-a-loan).

## Choosing a policy

```sh
xq policy list                       # all policies, where each comes from; * marks the one in use
xq policy use recommended            # for you: written to your config file in use
xq policy use recommended --project  # for this project: written to its .xq/config.json
XQ_POLICY=eager xq run -- xcodebuild -scheme MyApp test   # for this one job only
xq policy check eager                # run a policy against the current state and print its answer
```

The menu bar app has a **Policy** menu that does the same as `xq policy use` (without `--project`).

A policy is either built in (written in Swift) or a JavaScript script.

The policy in use comes from, in order: `XQ_POLICY`, then `"policy"` in the project's `.xq/config.json`, then
`"policy"` in your config file, then `cores`. If the project sets a policy, `xq policy use` without `--project`
tells you that the project's choice wins there. `xq history` records which policy let each job in, so you can
compare policies on real work.

## Bundled policies

| Name | Kind | Behavior |
|---|---|---|
| `cores` | built-in, default | One more job when the CPU cores used by builds and simulators leave room for another job, memory has room and the Mac is not hot. Tuned with `squeeze`, `coreLimit`, `cpuScope` and `discountOwnJobs` (see [configuration](configuration.md)). |
| `sims` | built-in | How many jobs fit is decided by memory. Each job is roughly "a build plus one simulator". Also checks memory pressure, heat and a start-up pause. CPU is not checked. |
| `agent` | built-in | Beyond `slots`, a job starts only when an agent (the MCP tool `admit`) or a person (`xq admit`) admits it. Rules you write in `policyOptions.autoAdmit` can admit for you. With `agentTimeoutSeconds`, the `cores` rule decides after that many seconds. See [The `agent` policy](#the-agent-policy). |
| `recommended` | script | Like `sims`, and also checks the cores used by builds and simulators. Options: `maxJobs`, `coreLimit` (default 1.5 × cores), `rampSeconds` (20), `maxThermal` (1). |
| `eager` | script | As many jobs as memory allows. No start-up pause and no CPU check. |
| `one-at-a-time` | script | Never more than `slots`. |
| `sims-and-cpu` | script | Job count from memory plus a light CPU check. An example of `policyOptions`. |
| `daytime` | script | Holds back during working hours. At night the built-in rule decides. An example of returning `undefined`. |

The scripts live in [`policies/`](../policies). They are installed next to xq's `bin` folder, in `share/xq/policies`:
Homebrew puts them in its `share/xq/policies` (`/opt/homebrew/share/xq/policies` with the default prefix), and
`./install.sh` in `$PREFIX/share/xq/policies` (`~/.local/share/xq/policies` by default). Every update replaces that
folder as a whole (`brew upgrade freddi-kit/xq/xq`, or `./install.sh` again), so don't edit them there. To change one,
copy it into a project's `.xq/policies/` or your `~/.xq/policies/` and edit the copy. A script with the same name
there hides the bundled one. When you run xq from a checkout, the package's `policies/` folder is used directly.

## Finding a policy

A name such as `team` is looked up as `team.js` in these folders. The first match wins:

1. `policies/` in the project's `.xq/` folder (the nearest `.xq/` at or above the current folder)
2. `~/.xq/policies/`
3. the bundled policies

`xq policy list` shows where each one comes from: `project`, `user`, `bundled` or `built-in`.

You can also give a path instead of a name. An absolute path (or one starting with `~`) is used as is. A relative
path is looked up in the project's `.xq/` folder first, then in `~/.xq/`. In a project's `.xq/config.json`, use a
name (or a path relative to `.xq/`, such as `policies/team.js`), not an absolute path, so that it works in every
clone.

## Writing a policy

Put a `<name>.js` file with a `decide(ctx)` function into the project's `.xq/policies/` (run `xq config init`
first if the project has no `.xq/` folder). Commit it, and everyone on the project gets the same rule. For a policy
that only you use, in every project, put it into `~/.xq/policies/` instead.

```js
// careful — waits for memory pressure and keeps builds under the core count.
function decide(ctx) {
  const limit = ctx.config.policyOptions?.coreLimit ?? ctx.machine.cores
  if (ctx.machine.memoryPressure >= 2) return { allow: false, reason: "memory pressure is high" }
  if (ctx.usage.buildCores >= limit) return { allow: false, reason: `builds use ${ctx.usage.buildCores.toFixed(1)} cores` }
  return { allow: true, reason: `job ${ctx.occupied + 1}` }
}
```

It shows up in `xq policy list` right away. The first comment line, `// name — summary`, is the description shown
there. Choose it with `xq policy use careful --project`, or `xq policy use careful` for yourself. The menu bar app
lists the scripts in `~/.xq/policies/` and the bundled ones, but not the scripts of a project.

- **Return** `{ allow, reason }`, a plain `true` or `false`, or `undefined` to let the built-in rule (`cores`)
  decide. `reason` appears in `xq status`, in the menu, and in the message of the waiting `xq run`.
- **Errors** (a syntax error, an exception, a missing file) fall back to the built-in rule, and the error is shown
  in `xq status`.
- **Admit and hold win.** A script is not asked about a job that is admitted or held (see
  [Admit and hold](#admit-and-hold)).
- **Keep it quick.** `decide` runs inside every waiting `xq run`, every few seconds. It runs in JavaScriptCore, which
  ships with macOS, with no file or network access.
- **Options**: put your own keys under `"policyOptions"` in the config file and read them from `ctx.config.policyOptions`.
  A project's `.xq/config.json` can set some of them and keep the rest of yours. Any other key you add to the config
  file is passed through as well.
- **Try it** with `xq policy check <name>`, which prints the `ctx` it was given and its answer. Each decision and
  each failure is also written to the log (`xq log --category policy`, see
  [Debugging](how-it-works.md#debugging)).

## The `ctx` object

| Key | Contents |
|---|---|
| `machine.cores` | Number of CPU cores |
| `machine.load1` | One-minute load average. It is inflated by idle simulator processes, so prefer `busyCores` or `usage` |
| `machine.busyCores` | Cores in use by the whole Mac, measured over 0.5 s just now |
| `machine.busyCoresAvg`, `machine.busyCoresPeak` | Cores in use on average and at the peak over the last minute of samples, this one included (see [The CPU over the last minute](how-it-works.md#the-cpu-over-the-last-minute)). `null` when the CPU was not sampled |
| `machine.cpuSamples`, `machine.cpuSeconds` | How many samples that is, and how far back they reach (seconds). `cpuSamples` is 1 when no other xq sampled the CPU in the last minute: the average is then this sample alone |
| `machine.cpuNearFull` | `true` when the samples reach back at least 40 s and their average is at least 90 % of the cores |
| `machine.efficiencyCores` | Number of efficiency cores (Apple silicon), `null` on a Mac with one kind of core |
| `machine.busyEfficiencyCores`, `machine.busyEfficiencyAvg` | Efficiency cores in use just now and on average over the last minute, `null` without efficiency cores |
| `machine.efficiencyFull` | `true` when the efficiency cores have been near full over the last minute (as `cpuNearFull`) |
| `machine.availableGB`, `machine.totalGB` | Memory that can be used right away, and total memory |
| `machine.thermal` | 0 nominal, 1 fair, 2 serious, 3 critical |
| `machine.memoryPressure` | 1 normal, 2 warning, 4 critical |
| `usage.buildCores` | Cores used by builds and simulators: xq jobs, watched programs outside xq, processes inside booted simulators, and the simulator itself. Other apps are not counted |
| `usage.ownCores` | Cores used by jobs running inside xq |
| `job` | The job asking to start: `id`, `kind` (`"job"`), `label`, `project`, `sims`, `cores`, `gb`. `null` in `xq status` when nothing is waiting. For a simulator to boot for a loan, `kind` is `"simulator"`, with `id`, `label`, `simulator` (its name), `sims` (its UDID), `cores` and `gb` (see [Booting a simulator for a loan](#booting-a-simulator-for-a-loan)) |
| `estimate` | Expected size of one job: `cores`, `gb`, `source`, learned from past runs of the same label or project |
| `reserveGB` | Memory to leave free for everything else |
| `running` | Running jobs: `id`, `label`, `project`, `sims`, `seconds` |
| `foreign` | Watched programs running outside xq: `pid`, `name`, `seconds` |
| `occupied` | `running` plus `foreign` roots: what counts against `slots` |
| `slots` | Jobs that always run |
| `youngestSeconds` | Seconds since the most recent job started, or `null` |
| `builtin` | What the built-in rule would say, without any admit or hold: `allow`, `reason`, `maxSlots`, `maxSlotsWhy` |
| `config` | The config in use as JSON, including your own keys: your config file with the project's `.xq/config.json` laid over it |

## The `agent` policy

With `agent`, a coding agent or a person decides which job starts next. Up to `slots`, jobs start as usual. Beyond
that, a job waits until it is admitted, with the MCP tool `admit` (see [`xq mcp`](how-it-works.md#the-mcp-server-xq-mcp))
or with `xq admit <job>`. Meanwhile `xq status`, the menu bar and the waiting `xq run` say:

```
waiting for an agent to admit it (xq admit 7, or the MCP tool admit)
```

```sh
xq policy use agent
claude mcp add xq -- xq mcp      # the agent can now admit jobs
```

A turn taken with `xq take` or the MCP tool `take` is a job too, so beyond `slots` it waits for an admit in the same
way. An agent that asks for a turn and gets `waiting for an agent to admit it` back can look at the queue with
`explain` and admit its own take, if that is what it was asked to manage. The same goes for an agent's own
`xq run`: it should run it in the background, not in a call that blocks it, so that it can still check `status` and
`admit` the job (`xq guide` tells agents this).

Only the job at the head of the queue waits for an admit: the jobs behind it wait for the queue (`#7 ... is waiting
ahead`). A job behind the head that is admitted keeps its place and starts after the head.

### Knowing what waits for an admit

xq does not decide when to admit: the agent (or you) does. xq tells what waits for an admit, for how long, and what
changed:

- `xq status` and the MCP tool `status` start with a line such as
  `Waiting for an admit: #31 MyApp sample build (2 min), #33 iPhone 17e boot for MyApp screenshots (40 sec)`
  (`none` when nothing does; the line is left out under other policies). `xq status --json` and the JSON of the MCP
  tool `status` have the same items in `waitingForAdmit` (left out under other policies). Like the rest of
  `xq status`, the line covers everyone's items, so `xq status` has no `--all`: only `xq wait --admit` and
  `wait_for_admit` tell yours from others'.
- The menu bar marks such a job, turn or simulator wait with **Needs an admit** and counts them in its header
  (`2 need an admit`).
- A waiting `xq run`, `xq take` or `xq sim take` says it again every 3 minutes while it waits for an admit:
  `#31 MyApp sample build: still waits for an admit (for 6 min): xq admit 31, or the MCP tool admit`.
- **One blocking call** tells an agent when to look: the MCP tool `wait_for_admit` (with `wait` up to 600 seconds),
  or `xq wait --admit` for a harness that wakes an agent when a background command exits, and for people. It returns
  when something of the caller's starts waiting for an admit, when something of the caller's that the cursor saw
  waiting for one no longer waits (it started, was admitted or held, left, or its loan began), when, while something
  of the caller's waits for one, a job or turn that ran ends or a simulator is given back (or shut down by xq), when
  something of the caller's that the cursor knew (a job or turn, waiting or running, or a wait to borrow a simulator)
  starts, is lent its simulator, ends, or leaves the queue without running, or at the deadline. That last case does
  not depend on admits: the item need not ever have waited for one, and nothing need wait for one now, so the end of
  a build the agent admitted is told too, and so is a job admitted from the menu before the agent saw it wait. Items
  of the caller's that appear during the call are followed too: a job queued, admitted and ended within one call ends
  that call. One look waits for ps and simctl at most 60 seconds (and never past the deadline). If they give no
  answer (a very busy Mac), what the state file and the process tree tell alone is still answered, with
  `late: true`: the caller's items that started, ended or left, and what else ended or was given back. With nothing
  to tell, the call goes on until the deadline and then says that it does not know what waits (`late: true`), with
  the cursor it was given. It never returns because the Mac has room. Its answer lists what waits for an admit
  (number, label, kind, how long), what else of the caller's waits and why, what changed (`changes`, each with a
  kind: `noLonger`, `ended`, `returned`, `started`, `lent` or `left`), and a cursor. When something of the caller's
  started, ended or left, the answer starts with `Something of yours started, ended or left.` (with `all`:
  `Something started, ended or left.`).

The agent then reads `explain` and `status` for the figures, and admits, holds, or leaves it, and calls the wait again
with the cursor. The cursor (such as `1765520000.250;31;30;1765519990;AAAA1111;30r,31w`) says where the last answer
left off: when it was read, what waited for an admit then, the last finished job in the history, the simulators given
back last, and the caller's items then and whether each ran (`r`) or waited (`w`). A cursor with five parts (from
0.8.0) still works; the caller's items are then followed from the cursor of the next answer. A call with a cursor
returns only for something new, so an agent that decided "not yet" is not woken by the same picture. Without a cursor, a call returns at once if something already waits. The cursor is worked out from the state
file (the history of finished jobs, in the order they ended, and when each simulator was given back), so nothing new
is stored, and it works across xq processes and after the MCP server restarts.

```sh
xq wait --admit                      # returns when something of yours waits for an admit, or starts, ends or leaves
xq wait --admit --cursor "<cursor>"  # the next change after the answer that gave the cursor
xq wait --admit --follow             # keeps printing a line for each change (a monitor for a whole session)
xq wait --admit --all --timeout 60   # everyone's, for at most a minute
```

`xq wait --admit` prints one line per item and per change on standard output
(`waits for an admit: #31 MyApp sample build (2 min)`, `changed: #31 MyApp sample build started (admitted (menu))`,
`changed: #30 Widgets tests (Widgets) ended: succeeded after 3 min`),
says on standard error why it returned and how to wait for the next change, and exits 0.

**Whose items.** By default the call covers the caller's own jobs, turns, loans and simulator waits: those whose
waiting process (`xq run`, `xq take`, `xq sim take`, or the MCP server) runs under the caller's process. For the MCP
tool and for `xq wait --admit`, that process is the first one above it that is not a shell (nor `nice`, `env` and the
like): the agent's process for an agent, which also started the agent's shells; the terminal's `login` (one tab) or
tmux for a person. `xq wait --admit --owner <pid>` names it, and `--all` (the tool's `all: true`) covers everyone's.
Subagents that share one agent process are not told apart. An `xq run` started with `&` or `nohup` from a shell that
has exited is handed to launchd, so nothing tells whose it is: it is listed apart, as `owner unknown`, to every caller.
Start background work through the agent's own way of running commands in the background instead (in Claude Code,
`run_in_background`), which keeps the shell.

The call reads only the state file every 2 seconds. It looks at the processes (`ps`) and, when someone waits for a
simulator, the simulators, only when the queue changed, and every 30 seconds otherwise, so many waiting agents cost
little. On a very busy Mac `ps` can take a long time; a look never runs past the call's deadline by more than a
second or two, and the answer then says `Not known what waits for an admit: ps or simctl gave no answer before the
deadline.`

If nobody answers, the job waits forever. To wait only for a while, set `agentTimeoutSeconds` in the config. After
that many seconds without an admit or a hold, the built-in `cores` rule decides for that job. The time counts from
when the job first waited for an agent, and starts again after `xq release`. Meanwhile the message ends with the
time left, for example `, or the built-in rule decides in 1 min`.

```json
{ "policy": "agent", "agentTimeoutSeconds": 120 }
```

A simulator to boot for a loan waits for an admit in the same way, beyond `slots`: see
[Booting a simulator for a loan](#booting-a-simulator-for-a-loan).

### Rules that admit by themselves: `autoAdmit`

An agent that watches for admits for hours often makes the same decision every time: "when at least 10 GB is free,
memory pressure is normal and the Mac is not hot, admit it, up to four at once". Write that down once, and xq applies
it instead of waiting for the agent:

```json
{
  "policy": "agent",
  "policyOptions": {
    "autoAdmit": [
      { "label": "MyApp UI test", "minAvailableGB": 10, "maxMemoryPressure": "normal", "maxThermal": "fair", "maxRunning": 4 },
      { "name": "screenshots", "kind": "boot", "maxRunning": 3, "minSecondsSinceStart": 60 }
    ]
  }
}
```

xq still does not decide by itself. It has no rules of its own and no defaults: without `autoAdmit`, nothing is
admitted by itself, and whatever no rule matches waits for an admit exactly as before. A person or an agent writes
the rules (in the config file, or in a project's `.xq/config.json`, since `policyOptions` is merged key by key); xq
only checks them. They apply only under the `agent` policy, and only where it waits for an admit: beyond `slots`, at
the head of the queue (or for a boot, once the simulator is free and its turn has come), and before
`agentTimeoutSeconds` runs out. Other policies, scripts included, never read them.

Each rule is an object of conditions. Every condition it has must hold; a condition left out is not checked. The
rules are checked in order, and the first one that matches admits.

| Key | The rule matches when |
|---|---|
| `name` | (Not a condition.) The name shown in the admit: `admitted (rule: <name>)`. Default: the `label`, or `rule <n>` |
| `label` | The label starts with this text |
| `project` | The project is this (the name of the folder the job or turn was started in). A simulator boot has no project, so it never matches |
| `kind` | It is one of these: `job` (`xq run`), `turn` (`xq take`, the MCP tool `take`), `boot` (the boot of a simulator for a loan: `xq sim take`, the MCP tool `sim_take`). A text or a list. Without it, the rule is for all three |
| `minAvailableGB` | At least this much memory is available, in GB (the `GB free` of `xq status`) |
| `maxMemoryPressure` | macOS memory pressure is at most this: `normal`, `warning` or `critical` |
| `maxThermal` | The thermal state is at most this: `nominal`, `fair`, `serious` or `critical` (or `0` to `3`). The words `xq status` uses work too: `normal`, `warm`, `hot`, `very hot` |
| `maxRunning` | Fewer than this many run now, counted as for `slots` (jobs and turns in xq, and watched programs outside it), so at most this many run once it starts |
| `minSecondsSinceStart` | The last job or turn started (for a boot: or the last simulator was lent to boot) at least this many seconds ago, so that its load shows before the next one comes. Memory figures lag behind a start: without this, a rule can let several in within seconds, up to `maxRunning` |

A rule that cannot be read never matches: an unknown key (a typo such as `minAvailableGb`), a value of the wrong
kind, or an entry that is not an object. So a mistake can only make xq admit less, never more. `explain` says what is
wrong with it, and so does `xq policy check`.

An admit by a rule is recorded like any other admit. The job's decision is `admitted (rule: MyApp UI test): 12.3 GB
free, memory pressure normal, thermal normal, 2 running` (the figures the rule checked), in `xq status` (and its
JSON's `decision`, with `by` set to `rule: MyApp UI test`), in the log, and in the history as the policy
`agent (rule: MyApp UI test)`. A simulator lent to boot by a rule keeps the admit too. `wait_for_admit` and
`xq wait --admit` tell it as a change of the caller's items:
`#31 MyApp UI test started (admitted (rule: MyApp UI test): 12.3 GB free, memory pressure normal, thermal normal, 2 running)`,
or `#33 MyApp screenshots: iPhone 17e is lent to it (admitted (rule: screenshots): 1 running)`. Something a rule
admits never shows as waiting for an admit, since it starts at its waiter's next check (every 2 seconds).

`explain` (the MCP tool) says which rule matches the job, or why none does:

```
auto-admit: rule MyApp UI test matches (12.3 GB free, memory pressure normal, thermal normal, 2 running): it is admitted beyond slots once nothing else stops it
auto-admit: no rule matches (MyApp UI test: 8.2 GB free (at least 10 needed); screenshots: it is a job, and the rule is for boot): beyond slots it waits for an admit
```

`xq status` names how many rules there are (`policy: agent (...beyond slots 1); auto-admit rules: 2`), and the menu
bar's Settings window shows `policyOptions` as written.

The rules are read from the config as the process that moves the job sees it: its own `xq run`, `xq take` or
`xq sim take` (in the folder it was started in), or the MCP server for `take` and `sim_take`. Rules in your own config
file apply everywhere; rules in a project's `.xq/config.json` apply to the jobs started in that project.

## Booting a simulator for a loan

Borrowing a simulator without a job (`xq sim take`, the MCP tool `sim_take`) does not take a slot, and lending one
that is already booted needs no room. Booting one that is shut down does: it costs about a core while it starts and
a couple of GB while it runs. So once the simulator is free and its turn has come, booting it is checked twice.

First, if `maxBootedSimulators` is set, at most that many simulators may be booted at once. Every booted simulator
counts, also those of jobs and those booted outside xq, and so does one just lent to boot that is still booting.
Beyond it the wait says `booting it waits for room: 4 of at most 4 simulators are booted (maxBootedSimulators)` until
one shuts down (idle shutdown, or **Shut down** in the menu bar). This holds under every policy. The menu bar's
**Sims** chip shows the limit and sets it for everyone. Under the `agent` policy an agent may set it too, with the MCP
tool `sim_limit` (`max: 0` for no limit); the change is logged, and the chip and `xq status`
(`at most 4 simulators booted`) show it. Under another policy, `sim_limit` only reads it.

Then booting it is let in like one more job:

- while fewer than `slots` jobs (and watched programs outside xq) are running, it boots at once;
- beyond `slots`, the policy decides:
  - `cores` and `sims` use the same checks as for a job (thermal state, free CPU, free memory, memory pressure),
    with a simulator's estimate of 1 core and 2 GB instead of a job's, and the ramp-up pause, which also counts
    the last simulator booted for a loan;
  - `agent` waits for an admit, unless a rule in `policyOptions.autoAdmit` matches it (`kind` `boot`, or a rule
    without `kind`; see [Rules that admit by themselves](#rules-that-admit-by-themselves-autoadmit)). `maxBootedSimulators`
    still applies. `agentTimeoutSeconds` counts from when the wait first asked for one;
  - a script is asked with `ctx.job.kind` set to `"simulator"`. It may return nothing to leave it to the built-in
    rule, as for a job.

`xq sim take --no-boot` never boots the simulator, so it skips both checks, and an admit skips both too. A job that borrows simulators
(`xq run --sim`, `xq take --sim`, `simulators` in the MCP tool `take`) gets the room check as a job, so its
simulators boot without another one.

While it waits, `xq sim take` prints
`#13 by hand in MyApp: waiting for iPhone 17e (place 1 of 1): booting it waits for room: waiting for an agent to admit it (xq admit 13, or the MCP tool admit)`,
`sim_take` answers with the same reason (its `blocker.kind` is the room reason's kind, such as `awaitingAgent` or
`resources`), and `xq status`, `sim_list` and the menu bar show it under the simulator. Under the `agent` policy, such
a wait is listed in `Waiting for an admit: ...` and reported by `wait_for_admit` and `xq wait --admit` (see
[Knowing what waits for an admit](#knowing-what-waits-for-an-admit)). An admit lets it boot
without the check: `xq admit 13`, the MCP tool `admit` with `job: 13`, or the menu bar's **Admit** next to the wait.
As for a job, the admit is refused while the simulator is lent or someone waits for it first.

## Admit and hold

An admit or a hold is a decision about one waiting job. It works under every policy, not only `agent`, and is kept
in the queue's state until the job starts or leaves the queue. A wait to borrow a simulator can be admitted too, so
that it boots the simulator without the room check (see
[Booting a simulator for a loan](#booting-a-simulator-for-a-loan)); it cannot be held or released.

| | What it does | Command | MCP tool |
|---|---|---|---|
| Admit | The job skips the room check: the policy, `maxSlots`, the start-up pause and the CPU and memory checks | `xq admit N [--reason R]` | `admit` |
| Hold | The job keeps waiting, with your reason, until it is admitted or released | `xq hold N --reason R` | `hold` |
| Release | Clears either one, so the policy decides again | `xq release N` | `release` |

What an admit does not change:

- **Queue order.** An admitted job still waits for the jobs ahead of it. Use `xq front` (or the tool `front`) as well
  to let it go first.
- **The rules that are always enforced.** It never overlaps a job that writes the same DerivedData, and a `--solo`
  job still runs alone.
- **Simulators.** While one of the job's simulators is lent to someone else, or someone who came earlier waits for
  it (`xq sim take`, the MCP tool `sim_take`), the admit is refused, by the command, the MCP tool and the menu (which
  shows no Admit button):
  `#12 MyApp UI tests uses iPhone 17e, which #11 shots waits for first. Admit it once the simulator is free (see xq sim list).`

A held job keeps its place in the queue, so the jobs behind it wait too. To let another job go first, move that one
to the front. An admit replaces a hold, and a hold replaces an admit.

`xq status` and the menu bar show each decision (for example `held (MCP): waits for the release build`), and the
waiting `xq run` prints the reason. The commands name the job and its place in the queue, for example
`admitted #12 MyApp tests: it starts when its turn comes, without the room check (place 1 of 2)`,
`held #12 MyApp tests: <reason> (place 1 of 2)`, `released #12 MyApp tests: the policy decides again (place 1 of 2)`
and `moved #12 MyApp tests to the front of the queue (place 1 of 3)`. The menu bar shows an **Admit** button on the
first waiting job when it waits for room or is held. `xq history` records `(admitted)` after the policy of a job that was admitted.

Under the `agent` policy, a hold takes a job out of what waits for an admit (it waits for the hold instead), and a
release puts it back: `wait_for_admit` and `xq wait --admit` then report it as new.

## Comparing policies

Run the same workload under different policies and compare wall time, failures and per-job times:

```sh
XQ_POLICY=one-at-a-time ./scripts/uitest.sh
XQ_POLICY=recommended   ./scripts/uitest.sh
XQ_POLICY=eager         ./scripts/uitest.sh
xq history 20           # duration, CPU, memory and policy of each job
```

The test script must start its `xq run` jobs in parallel (in the background), so that xq, not the script, decides
how many run at once.
