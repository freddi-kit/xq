# Configuration

## Where things live

xq keeps three kinds of files apart:

| What | Where | Shared with |
|---|---|---|
| Project settings | the nearest `.xq/` folder at or above the current folder | everyone who works on the project (commit it) |
| Your own settings | `~/.xq/` | every project on your Mac |
| State | `~/Library/Application Support/xq/` | every xq process on your Mac |

The policies that come with xq are installed next to its `bin` folder, in `share/xq/policies`: Homebrew's
`share/xq/policies` (`/opt/homebrew/share/xq/policies` with the default prefix), or `$PREFIX/share/xq/policies`
(`~/.local/share/xq/policies` by default) with `./install.sh`. When you run xq from a checkout (`.build/debug/xq`),
the package's `policies/` folder is used instead.

Set `XQ_HOME` to a folder to keep both your settings and the state there, for example to experiment without
touching the real queue. Project `.xq/` folders still apply.

### Project settings: `.xq/`

This is the recommended way to share settings and custom policies, the same way other tools use a dot-folder in
the repository. Make the folder with `xq config init`. It goes at the top of the git repository, or in the current
folder outside git.

| File | What it is |
|---|---|
| `.xq/config.json` | Only the keys this project changes. They are laid over your own config file. `policyOptions` is merged key by key, so a project can change one option and keep the rest |
| `.xq/policies/*.js` | Policy scripts for this project. They come before yours and the bundled ones |

For example, a repository `MyApp/` that uses its own policy has two small files. `MyApp/.xq/config.json`:

```json
{ "policy": "team" }
```

`MyApp/.xq/policies/team.js`:

```js
// team — at most two jobs at once, and none while memory is tight
function decide(ctx) {
  if (ctx.machine.memoryPressure >= 2) return { allow: false, reason: "memory pressure is high" }
  return { allow: ctx.occupied < 2, reason: `job ${ctx.occupied + 1} of 2` }
}
```

Every `xq run` started anywhere inside `MyApp/` uses the `team` policy. Other projects are not affected, and
everyone who clones the repository gets the same rule.

```sh
xq config init                    # make .xq/ with an empty config.json and a policies/ folder
xq policy use team --project      # write "policy" to the project's .xq/config.json
```

Project settings apply to commands run inside the project: each `xq run` uses the settings seen from its own
folder. The menu bar app is not inside any project, so it shows and changes your own settings.

### Your own settings: `~/.xq/`

| File | What it is |
|---|---|
| `config.json` | The default config file (its name is `default`). Written with defaults the first time xq runs |
| `configs/<name>.json` | More config files. Make one with `xq config new <name>` (it starts as a copy of the one in use) |
| `active-config` | The name of the config file in use, written by `xq config use` and the menu |
| `policies/*.js` | Your own policy scripts (see [policies](policies.md)) |

The config file in use comes from, in order: `XQ_CONFIG` (a name or a path), then `active-config`, then `default`.
The project's `.xq/config.json` is then laid over it.

```sh
xq config              # your config file, the project's (if any), and the result in use here
xq config list         # all your config files
xq config new night    # copy the one in use to configs/night.json
xq config use night    # switch for everyone
XQ_CONFIG=night xq run -- xcodebuild -scheme MyApp test   # one process only
xq config path         # the path of your config file in use
```

Unknown keys are kept. Put your own keys under `"policyOptions"` for policy scripts to read. `policyOptions.autoAdmit`
is read by xq itself, for the `agent` policy (see [Rules that admit by themselves](policies.md#rules-that-admit-by-themselves-autoadmit)).

### Seeing the config in use

The menu bar's **Settings** button (next to **Quit**) opens the **xq Settings** window. It names the config file in
use and its path, and says when `xq config use` or `XQ_CONFIG` chose it. **Open** opens the file in its app (or
shows it in the Finder when no app opens `.json`), and **Finder** shows it in the Finder.

Below is every key, in the same groups as [Keys](#keys), with its value, its default and its meaning. A value that
differs from the default is orange, with a dot. Gray words stand for values xq works out itself: `automatic`,
`learned`, `core count`, `no limit`. Keys that xq does not know (a typo, or a key of another version) are listed
under **Not known to xq**: xq ignores them.

The window is read only: change the values in the file. While it is open it reads the file again every 2 s. Like the
rest of the menu bar app, it shows your own settings (when a project's `.xq/config.json` applies where the app was
started, the window says so). On the command line, `xq config` shows the same, with the project's keys laid over
them.

<p align="center">
  <img src="images/settings-light.png" width="400" alt="The xq Settings window for the config default in ~/.xq/config.json, with Open and Finder buttons, and a table of keys with value, default and meaning, grouped Queue, Size of a job, Built-in policies and Simulators. slots 2, policy agent, watch with uitest.sh, idleShutdownMinutes 5 and maxBootedSimulators 3 are marked in orange; the unknown key colour is listed under Not known to xq">
  <img src="images/settings-dark.png" width="400" alt="The same Settings window in dark mode">
</p>

### State: `~/Library/Application Support/xq/`

| File | What it is |
|---|---|
| `state.json`, `state.lock` | The queue, leases, waits for simulators and history. Edited only under the lock. Don't edit it by hand while xq runs |
| `idle.json` | When each simulator became unused (for idle shutdown) |
| `returned.json` | When each simulator was last given back (for idle shutdown: apps already running then do not keep it booted) |
| `last-simulators.json`, `last-simulators.lock` | The last list of simulators, shown when `simctl` does not answer in time (see [A status on a very busy Mac](how-it-works.md#a-status-on-a-very-busy-mac)) |
| `cpu-samples.json`, `cpu-samples.lock` | The CPU samples of the last two minutes, from every xq on the Mac (see [The CPU over the last minute](how-it-works.md#the-cpu-over-the-last-minute)). Safe to delete |

xq writes its log to Apple's unified logging, not to a file. See [Debugging](how-it-works.md#debugging).

## Keys

### Queue

| Key | Default | Meaning |
|---|---|---|
| `slots` | `1` | Jobs that may always run at once. A watched program outside xq counts as one |
| `maxSlots` | automatic | Upper limit on jobs at once (for the built-in policies). When it is reached, `xq status` says `no room for one more: 2 of at most 2 jobs at once are running` |
| `policy` | `cores` | Decides whether one more job fits beyond `slots`, and whether a simulator may be booted for a loan (see [Booting a simulator for a loan](policies.md#booting-a-simulator-for-a-loan)): `cores`, `sims`, `agent` (an agent or a person admits each job, and each simulator to boot for a loan, see [the `agent` policy](policies.md#the-agent-policy)), the name of a policy script, or a path to a `.js` file (see [policies](policies.md#finding-a-policy)). `XQ_POLICY` overrides it |
| `policyOptions` | none | Free-form options for policy scripts (`ctx.config.policyOptions`). One key of it is xq's own: `autoAdmit`, rules that admit a job, a turn or a simulator boot by themselves under the `agent` policy (see [Rules that admit by themselves](policies.md#rules-that-admit-by-themselves-autoadmit)). The Settings window shows it as written |
| `agentTimeoutSeconds` | `0` | With the `agent` policy: after this many seconds without an admit or a hold, the built-in `cores` rule decides for the job. `0` waits for an agent forever |
| `exclusiveDerivedData` | `true` | `true`: a DerivedData folder (the `-derivedDataPath`, or without one the folder the job was started in) is used by one job at a time. Only two `xcodebuild test-without-building` jobs, which only read the build products, may share it. `false`: test jobs may share it with each other too. A test job is an `xcodebuild` whose only actions are `test`, `test-without-building` or both, or any other command run with `--sim` (for example a UI test script such as `scripts/uitest.sh`). `xcodebuild build` stays a build even with `--sim`. A build still gets the folder to itself: a test waits for a build, and a build waits for tests. The same goes for an `xcodebuild` outside xq with the same `-derivedDataPath`. On by default because two tests that build first (`xcodebuild test`, or scripts that run `build-for-testing` first) can collide on Xcode's build database when they build at the same moment |
| `nice` | `10` | `nice` value for commands (0 for none; `xq run --no-nice` per job) |
| `watch` | `["xcodebuild"]` | Process names that count as busy when they run outside xq. Script names work too (e.g. `uitest.sh`), which also keeps jobs out of the gaps between a script's steps |

### Size of a job

Used by the built-in policies, and given to scripts as `ctx.estimate`. If not set, xq learns them. Every running job
is measured every 5 s: the command and its descendants, plus the processes inside its borrowed simulators. The
estimate averages the last 10 runs with the same label, then the same project, then any job. Until there are 3
runs, the measurements are blended with a guess from the machine size (half the cores, an eighth of the memory).
`xq run --cores N --mem GB` overrides both.

| Key | Default | Meaning |
|---|---|---|
| `jobCores` | learned | CPU cores one job uses |
| `jobGB` | learned | Memory one job uses, including its simulator (GB) |
| `reserveGB` | 10% of memory, at least 4 GB | Memory to leave free for everything else (GB) |

### Built-in policies

| Key | Default | Meaning |
|---|---|---|
| `maxThermal` | `1` | Add a job only while the thermal state is at most this (0 nominal, 1 fair, 2 serious) |
| `rampSeconds` | `90` | Add a job only this many seconds after the last one started, so its start-up load is visible first |
| `cpuScope` | `builds` | How free CPU is measured. `builds`: only cores used by builds and simulators (other apps are ignored). `machine`: the whole Mac, measured over 0.5 s |
| `coreLimit` | core count | Cores that may be busy. Above the core count, it packs more in |
| `squeeze` | `false` | Add a job if any CPU is free at all, even less than one job's estimate (memory and heat are still checked) |
| `discountOwnJobs` | `false` | With `cpuScope: machine`, subtract the cores used by xq's own jobs |

The one-minute load average is not used for decisions. Idle processes inside booted simulators inflate it. It can
read 200 on a Mac whose CPU is half idle.

The built-in policies decide by the CPU sample taken at that moment (0.5 s). Next to it, `xq status`, the MCP tool
`explain` and a policy script's `ctx.machine` show the last minute of samples, which no setting changes (see
[The CPU over the last minute](how-it-works.md#the-cpu-over-the-last-minute)):

| Value | What it is |
|---|---|
| Average over 1 min | Cores in use on average over the samples of the last 60 s, each weighted by how long it measured (`busyCoresAvg`) |
| Peak over 1 min | Cores in use in the busiest of those samples (`busyCoresPeak`) |
| Near full | The samples reach back at least 40 s, and their average is at least 90 % of the cores (`cpuNearFull`). `xq status` and `explain` then say `warning: CPU near full for the last minute`, with the load average as context |
| E-cores full | The same for the efficiency cores of Apple silicon (`efficiencyFull`). On an Intel Mac, which has one kind of core, there is no such value |

### Simulators

| Key | Default | Meaning |
|---|---|---|
| `leaseMinutes` | `60` | Length of a lease from `xq sim take` or the MCP tool `sim_take`, and the time limit of a turn taken with `xq take` or the MCP tool `take` (minutes) |
| `idleShutdownMinutes` | `3` | Shut down a simulator after it has been unused this long (0 to never) |
| `idleShutdownIgnoresIdb` | `true` | `true`: an `idb_companion` (idb's helper, which stays running for each simulator it has touched) never keeps a simulator booted. `false`: it counts like any other process with the simulator's UDID in its arguments, so only one started after the simulator was last given back keeps it booted (see [Idle shutdown](how-it-works.md#simulators)) |
| `idleShutdownWhileWaiting` | `true` | `true`: idle shutdown also counts down for a simulator that only waiting jobs hold (one a waiting job named, or a loan whose holder's waiting job uses it as it is); the job boots it again when it starts. `false`: those stay booted while the job waits (see [Idle shutdown](how-it-works.md#simulators)) |
| `neverUse` | `[]` | UDIDs that are never lent out (compared without case). `xq status` shows them as `never lent`, `--sim`, `xq sim take` and `sim_take` refuse them, `xq run` does not borrow them from `-destination`, and `--sim all` leaves them out |
| `keepBooted` | `[]` | UDIDs that are never shut down, not even by `xq sim tidy` |
| `maxBootedSimulators` | no limit | The most simulators booted at once. Beyond it, booting one for a loan (`xq sim take`, `sim_take`) waits until one shuts down. Every booted simulator counts, also those of jobs and those booted outside xq. The menu bar's **Sims** chip shows and sets it, and under the `agent` policy an agent may set it with the MCP tool `sim_limit` (see [Booting a simulator for a loan](policies.md#booting-a-simulator-for-a-loan)). `0` or less means no limit |

## Environment variables

| Variable | Effect |
|---|---|
| `XQ_HOME` | One folder for both your settings and the state, instead of `~/.xq/` and `~/Library/Application Support/xq/` |
| `XQ_CONFIG` | Config file for this process (a name or a path) |
| `XQ_POLICY` | Policy for this process |
| `XQ_XCODE` | Xcode to use: an `.app` path or a version such as `26.2` |

Given to the command that `xq run` runs:

| Variable | Value |
|---|---|
| `DEVELOPER_DIR` | The chosen Xcode |
| `XQ_JOB_ID` | The job number. A nested `xq run` sees it and starts at once. Set it yourself to run inside a turn taken with the MCP tool `take` |
| `XQ_SIM_UDID` | The first borrowed simulator |
| `XQ_SIM_UDIDS` | All borrowed simulators, comma-separated |

## Choosing the Xcode

1. `xq run --xcode <.app path or version>`
2. `XQ_XCODE`
3. `DEVELOPER_DIR`
4. `xcode-select -p` (skipped when it points at the Command Line Tools)
5. The newest installed Xcode

If the Xcode asked for in 1 or 2 is missing, or none is found at all, xq says so and exits with code 3.
`xq xcode` shows the choice and the reason. `xq status`, the menu and `xq history` show which Xcode each job used.
