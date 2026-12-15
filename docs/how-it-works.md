# How it works

## No daemon

xq has no background service. Each `xq run` waits for its own turn. All of them share one state file,
`state.json` in `~/Library/Application Support/xq/`, and change it only while holding `state.lock` (`flock`). The
menu bar app reads the same file. Nothing needs to be running for the queue to work, and nothing is left half-done
if a process dies.

Settings are separate from the state. Each xq process reads your config from `~/.xq/` and lays the nearest
project's `.xq/config.json` over it, so jobs from different projects can use different policies in the same queue.
See [Configuration](configuration.md#where-things-live).

## Life of a job

1. **Enqueue.** `xq run` adds a job with its label, folder, command, borrowed simulators and Xcode. The simulators
   are those of `--sim`, or else the ones that xcodebuild's `-destination` names (see
   [Simulators](#simulators)).
2. **Wait.** Until its turn comes, the job polls the state:
   - The head of the queue reads the process table and asks the policy every 2 s.
   - Every job behind it only reads the state file every 3 s, so many waiting jobs cost almost nothing.
   - A policy script is asked *before* the lock is taken, so a slow one never blocks other xq processes.

   When the reason changes, `xq run` says so, with its place in the queue:
   `#12 MyApp tests: waiting (place 2 of 3): <why>`. If a policy script fails, it says
   `the policy failed: <why> (using the built-in rule)`.
3. **Start.** Under the lock, xq checks everything again:
   - queue order;
   - a hold (`xq hold`, or the MCP tool `hold`);
   - DerivedData conflicts;
   - `--solo`;
   - the policy, beyond `slots` (skipped for an admitted job);
   - simulator leases, and earlier waits for the same simulators (see [Simulators](#simulators)).

   If all of them pass, the job starts. Borrowed simulators are booted if needed. The command runs with `nice`
   (10 by default) and with `DEVELOPER_DIR` set to the chosen Xcode.
4. **Run.** Every 5 s xq measures the job's CPU and memory: the command, its descendants, and the apps inside its
   simulators. Memory is each process's physical footprint, as in Activity Monitor, so shared simulator pages are
   not counted many times.
5. **Finish.** xq records the exit status, duration, average cores, peak memory and the policy in the history, and
   returns the simulators. `xq run` says `#12 MyApp tests: done, succeeded  3 min` and exits with the command's own
   exit code.

Signals (`Ctrl-C`, `SIGTERM`, `SIGHUP`) sent to `xq run` are forwarded to the command and all its descendants. A job
that is still waiting is withdrawn instead.

An `xq run` inside a job's command runs right away and says `inside #1 outer, running without waiting`. xq knows it
is inside from `XQ_JOB_ID`, or, when a script cleared the environment (for example with `env -i`), from the job's
`xq run` being above it. It first notes each simulator it uses (from `--sim` or `-destination`): one the job
borrowed (`[xq] #1 outer: note simHeld: iPhone 17e is already borrowed by this job, so the command uses it as it is`),
one that is already yours (`note simHeld: iPhone 17e is already yours (lent to #4 by hand), so the command uses it as it is`,
see below), or one the job did not borrow:
`[xq] #1 outer: note simNotTaken: iPhone 17e is not one of this job's simulators, so it is used without being borrowed (borrow it for the job: xq run --sim "iPhone 17e")`.

### Nothing waits for itself

xq never makes a process wait for the job or turn it runs inside, or for a simulator loan that is its own: that
wait would never end. A loan without a job (`xq sim take`, the MCP tool `sim_take`) is *yours* when:

- `XQ_JOB_ID` names its number (`XQ_JOB_ID=13 xq run -- xcodebuild -scheme MyApp test`);
- its owner (`xq sim take --owner`) is this shell or a process above it; or
- its *taker*, the shell that ran `xq sim take`, is this shell or a process above it. So a loan taken without
  `--owner` is still that shell's.

An agent's loan (`sim_take`) is yours only by its number in `XQ_JOB_ID`, since one agent process may run several
agents, as with an agent's turn. In the state file, a lease and a simulator wait keep the taker in `taker`. When `ps`
leaves a process out, xq asks the kernel for its parent, so these checks still find what is above a process.

Each command then either uses what is already held, or fails at once and says why:

- `xq run` inside a job runs right away (see above), and inside a turn too (see
  [Turns without a command](#turns-without-a-command-xq-take)). A simulator it would borrow that is already yours
  is used as it is (note `simHeld`, see [Simulators](#simulators)).
- A job is not held behind a waiting job that waits for a simulator lent to this job's own script or shell (whose
  owner or taker is above the job's `xq run`), as long as this job does not need that simulator. That loan ends only
  after this job does, so first come, first served would never end there. Nobody shares the simulator this way.
- `xq take` inside a job or a turn (named by `XQ_JOB_ID`, or above the shell) fails with exit code 1:
  `inside #1 outer, which already has a turn: run the work here without xq take (a new turn would wait for that one)`.
  A second `xq take` for the same owner still prints the number of the turn it holds.
- `xq take --sim` does not borrow a simulator that is already yours; the turn uses it as it is (note `simHeld`). So
  does the MCP tool `take` for one lent to a shell above the server (`xq sim take --owner`). It refuses one lent or
  waited for through the agent's own process with `sim_take`, since it cannot tell which agent's it is (see
  [Turns for an agent](#turns-for-an-agent)).
- `xq sim take` of a simulator that is already yours, or that the job or turn it runs inside borrowed, prints the
  UDID at once (note `simHeld`). Inside a job or a turn, a new loan without `--owner` is kept for that job (see
  [Simulators](#simulators)).
- `xq wait` inside a job or a turn fails with exit code 1:
  `inside #1 outer: waiting for the queue to empty would wait for this job too, which never ends while this runs (give the number of the job to wait for: xq wait <number>)`.
  `xq wait 1` with the number of that job or turn says the same, without the part in parentheses. It also refuses a
  number that waits for that job or turn, itself or through the jobs it waits behind (the same DerivedData, a
  `--solo` job, only this job holding the slots, a simulator lent to this job or to a loan of yours):
  `#16 waits for #15 outer, which this shell runs inside: waiting for it would never end while this runs`. For a loan
  of yours:
  `#1 MyApp script is yours (this shell's, or named by XQ_JOB_ID): waiting for it would never end (return it with xq sim give 1)`.
  With an agent's turn held above the shell, `xq wait`, or `xq wait` with that turn's number, fails:
  `#12 MyApp in Xcode is an agent's turn held above this shell, and the queue waits until it is given back. If it is yours, give it back first (the MCP tool give); otherwise wait for one job: xq wait <number>`.
- The MCP tool `sim_take` refuses a simulator that a turn of the agent's own process holds or has queued for (see
  [Simulators for an agent](#simulators-for-an-agent)).

Where xq cannot tell that a loan is yours (another shell's loan, or an agent's without `XQ_JOB_ID`), it waits for
it, and says so (note `simLent`). `xq sim take` of a simulator that an agent's turn above the shell holds waits too,
and says how to use it if the turn is yours:
`#12 MyApp in Xcode is an agent's turn held above this shell, and it has iPhone 17e; this waits for it. If that turn is yours, use it as it is: XQ_JOB_ID=12 xq sim take "iPhone 17e" prints it at once`.

## Turns without a command (`xq take`)

Some work cannot be wrapped in `xq run`: building, testing and running an app in Xcode, by hand or by an agent
through Xcode's MCP tools (`BuildProject`, `RunAllTests`, `RunSomeTests`, `RunProject`, device interaction). Xcode
does it inside Xcode.app and never starts `xcodebuild`, so the queue would not see it. A *take* is a job without a
command that holds a turn for such work:

1. **Wait.** `xq take` (or the MCP tool `take`) adds a job and waits for it exactly like `xq run`: the same queue,
   the same policy, the same admit and hold. Under the `agent` policy, a take beyond `slots` waits for an admit like
   any other job. `Ctrl-C` while it waits withdraws it, and `--no-wait` fails at once (exit code 1) if the turn
   cannot start now: `the turn cannot start now: <why>`. Its label is `by hand in <folder>` unless `--label` says
   otherwise.
2. **Hold.** When its turn comes, it holds one slot and its simulators (booted, unless `--no-boot`; `--sim all`, or
   `simulators: ["all"]` in the MCP tool `take`, holds every simulator but those in `neverUse` and boots none) and
   prints the job number. From then on the turn belongs to its *owner*: the process given with `--owner`, by default the parent of
   `xq take` (usually your shell). In a script, pass `--owner $$`.
3. **Work inside it.** Commands run under the owner of an `xq take` are inside the turn, and so is an `xq run`
   started with `XQ_JOB_ID` set to the take's number (the only way into a turn taken with the MCP tool `take`; see
   [Turns for an agent](#turns-for-an-agent)):
   - such an `xq run` starts at once (it says `inside #7`), with `XQ_JOB_ID` set to the take's number and the
     take's simulators in `XQ_SIM_UDID` and `XQ_SIM_UDIDS`. An `xq run --sim` that names a simulator the take did not
     borrow is refused, unless that simulator is already yours (see
     [Nothing waits for itself](#nothing-waits-for-itself)). A simulator in `-destination` that the take borrowed is
     used as it is
     (`[xq] #7 <label>: note simHeld: iPhone 17e is already borrowed by this turn, so the command uses it as it is`),
     and so is one that is already yours
     (`note simHeld: iPhone 17e is already yours (lent to #4 by hand), so the command uses it as it is`). One that
     the take did not borrow is not an error: the command runs, and xq says
     `[xq] #7 <label>: note simNotTaken: iPhone 17e is not one of this turn's simulators, so it is used without being borrowed (take the turn with it: xq take --sim "iPhone 17e")`.
     While it runs, its pid is kept in the take's `inside` list;
   - an `xcodebuild` there is not counted again as a program running outside xq.
4. **End.** The turn ends with whichever comes first:
   - `xq give [N]` (without a number, the turn held by this shell or one of its parents). The history records it as
     succeeded. `xq give` gives back only your own turn: one held by this shell or a process above it, or one that
     still waits and was started from this shell (its `xq take` runs under this shell). Someone else's turn (another
     shell, an agent's MCP turn, or one still waiting in another terminal) needs `--force`. A simulator is given back
     with `xq sim give`;
   - the owner exits. The next xq call cleans it up and records it as succeeded;
   - its time limit, `--minutes` (default `leaseMinutes`). The history records it as `ran out of time`.

`xq status` shows a running take with `owner pid N` (its owner's pid) and
`a turn taken without a command (give it back with xq give 7), ends in 42 min`, and the menu card says
`turn taken, ends in 42 min`. `xq cancel`, the MCP tool `cancel` and the menu's **Stop** take the turn back without
sending any signal, since its pid is the owner (a shell or an agent). `xq cancel --kill` never kills anything for a
take. A simulator's wait or loan is not a job: give it back with `xq sim give`.

In the state file, a take is a job with an empty command, which older versions of xq keep as it is. Its time limit is
the field `until`, a take made with the MCP tool `take` has `agentTake: true`, and the `xq run` processes inside it
are in `inside`. An older xq that rewrites the state may drop these fields: the take then still ends when its owner
exits, but an MCP take is treated like an `xq take` again (everything under the agent's process is inside it) until
every `xq mcp` and `xq run` of the older version has exited.

## Cleaning up after crashes

If an `xq run` is killed with `SIGKILL`, or the Mac sleeps in the middle of a job, its entry stays in the state
file. Every xq process cleans up before it decides anything. A job or lease is removed only when **all** of these
hold:

- its process is missing from a process table taken *after* the entry was written;
- the table is not empty (a failed `ps` never removes anything);
- `kill(pid, 0)` confirms that the process is really gone.

For a take that is running, the process is its owner. A take whose time limit has passed is removed too, and so is
an `xq run` in a take's `inside` list whose process is gone. A wait for a simulator is removed when its waiter (the
`xq sim take` process, or the `xq mcp` server) is gone.

Each removal is logged in the `tidy` category, with the reason. So is each time the last check kept an entry whose
process was alive but missing from `ps` (see [Debugging](#debugging)).

## What counts as busy

- **Jobs in xq**: everything started by `xq run`.
- **Programs outside xq**: processes named in `watch` (default `xcodebuild`) that were not started by xq. A script
  and the `xcodebuild` inside it count as one. A script that is itself waiting in xq doesn't count, so two scripts
  never wait for each other. Neither does an `xcodebuild` under the owner of an `xq take`, or under an `xq run`
  inside a take: the take already counts. An `xcodebuild` that an agent starts without `xq run` does count, even while
  another agent of the same process holds a turn.
- **Takes**: a turn taken with `xq take` or the MCP tool `take` counts as a running job until it is given back.
- **Same DerivedData**: two jobs with the same `-derivedDataPath` (or, without one, started in the same folder)
  never overlap. The exception is two `xcodebuild test-without-building` runs, which only read the build products.
  xq also waits for an `xcodebuild` outside xq that uses the same `-derivedDataPath`.
  With `exclusiveDerivedData: false`, test jobs may share it with each other too, and only builds get it to
  themselves (see [Configuration](configuration.md#queue)).

### The CPU over the last minute

xq samples the CPU over half a second: the time each core spent busy, from the kernel's per-core counters. On a busy
Mac one sample swings a lot: `6.6/10` one moment, `10/10` the next. So `xq status` shows the last minute of samples
next to it:

```
Machine: CPU 6.6/10 cores in use now, 9.4 avg over 1 min (peak 9.9, 31 samples over 1 min), load 470.1/10 cores (47.01), …
  warning: CPU near full for the last minute: 9.4/10 cores in use on average (load average 470.1, for context only: xq does not decide by it)
  E-cores full for the last minute: 2.0/2 efficiency cores in use on average (the other cores: 7.4/8)
```

- **The average** weighs each sample by how long it measured; **the peak** is the busiest sample.
- **The warning** comes when the samples reach back at least 40 s and their average is at least 90 % of the cores.
  It says what was measured, nothing more. The load average comes with it as context only: xq leaves it out of its
  decisions (see [Built-in policies](configuration.md#built-in-policies)).
- **E-cores full**: Apple silicon has performance and efficiency cores. While simulators boot and run, the background
  work inside them (their daemons run at background priority) can keep the efficiency cores at 100 % while the
  performance cores are partly idle. A figure for the whole Mac hides that, so it is shown apart when the efficiency
  cores have been near full for the last minute. Which cores are efficiency cores comes from the device tree
  (`cluster-type`), checked against `hw.perflevel1.logicalcpu`. An Intel Mac has one kind of core and shows nothing
  apart.

`xq status --json` and the MCP tools `status` (in `machine`) and `explain` (in `machine` and `ctx.machine`), and a
policy script's `ctx.machine`, give the same as values: `busyCoresAvg`, `busyCoresPeak`, `cpuSamples`, `cpuSeconds`, `cpuNearFull`,
`efficiencyCores`, `busyEfficiencyCores`, `busyEfficiencyAvg`, `efficiencyFull`, and the lines in `notes` (see
[The ctx object](policies.md#the-ctx-object)). The built-in policies still decide by the sample taken at that moment.

**Where the samples come from.** `xq` commands are short-lived, so the samples are kept in `cpu-samples.json` in the
state folder (`XQ_HOME` moves it with the rest), for every xq on the Mac to add to and read:

- every xq that samples the CPU adds its sample: `xq status`, the MCP tools `status` and `explain`, `xq policy check`,
  and each waiting `xq run` or simulator wait at each of its checks (every 2 s);
- the menu bar app adds one at each refresh. While its menu is closed it takes no sample of its own; it adds the CPU
  time used since its last refresh instead (every 10 s while something runs or waits, every 30 s when idle).

So while anything runs or waits, there are samples. When nothing does and the menu bar app is not running, there may
be none: the status then shows the sample taken just now, and says so: `CPU 3.1/10 cores in use (one sample: no
others from the last minute)`.

The file keeps two minutes of samples, at most 300 (a few kilobytes). A write replaces it in one step, so a reader
never sees half of one. Writers take turns with `flock` on `cpu-samples.lock`, never waiting: a sample that finds the
lock taken is not kept, and another comes soon. A sample less than a second after the newest one is not written
either. A missing, unreadable or old file is the same as no samples, and deleting it is harmless.

## Simulators

- **Naming.** A simulator is found the same way everywhere (`--sim` of `xq run` and `xq take`, `xq sim take`,
  `xq sim give`, and the MCP tools `take`, `sim_take` and `sim_give`): by name (the newest OS wins if several share
  it), by UDID, or by the first characters of a UDID (at least 4, and they must name only one simulator), such as
  the 8 that `xq status` shows. `xq run`, `xq take` and the MCP tool `take` also accept `all`. They fail the same
  way: `no such simulator: X (see xq sim list)` (`(see sim_list)` in the MCP tools), and
  `iPhone 17e (1A2B3C4D) is never lent (neverUse in the config)`, which `xq sim take` and `sim_take` say too.
- **Which simulators a job uses.** `xq run --sim` names them (repeat it for more). Without `--sim`, `xq run` reads
  xcodebuild's `-destination` (`xcrun` or `env` may come before `xcodebuild`; `-destination=<spec>` works too):
  - `id=<UDID>` borrows that simulator, and `name=` the simulator of that name and platform, with the OS that `OS=`
    gives, or the newest. Each `-destination` borrows one. xq says
    `#12 MyApp UI tests: borrows iPhone 17e from -destination (--no-auto-sim borrows none)`;
  - generic destinations (`generic/platform=iOS Simulator`), macOS and devices borrow nothing, and so does an
    `xcodebuild` without `-destination` that runs no tests. Nothing is said;
  - when xq cannot tell, it borrows none and says why (note `simUnknown`): for a command that is not `xcodebuild` (a
    script, fastlane), for `xcodebuild test` or `test-without-building` without `-destination`, and for a
    `-destination` that names no simulator of this Mac (an unknown `id=`, an unknown `name=`, or neither). For
    example:

    ```
    [xq] #12 MyApp UI tests: note simUnknown: xcodebuild runs tests without -destination, so xq cannot tell which simulators it uses and borrows none. If it uses one, run it with --sim "<name or UDID>" (or --sim all); --no-auto-sim hides this note
    ```

    The menu card of such a job says `sims unknown`. xq still watches the job while it runs, and borrows the
    simulators it finds then (see below);
  - a simulator in `-destination` that is in `neverUse` is not borrowed (note `simNeverLent`):
    `note simNeverLent: iPhone 17e (1A2B3C4D) in -destination is never lent (neverUse in the config), so it is not borrowed`;

  A simulator the job would borrow (from `-destination` or `--sim`) that is already yours (see
  [Nothing waits for itself](#nothing-waits-for-itself)) is used as it is, not borrowed again, which would wait for
  that loan: for example a script's `xq sim take`, or a loan named by `XQ_JOB_ID`. The command still gets it in
  `XQ_SIM_UDID` and `XQ_SIM_UDIDS`, and xq says (note `simHeld`)
  `note simHeld: iPhone 17e is already yours (lent to #4 by hand), so the job uses it as it is`. One lent to someone
  else (another shell's loan, or an agent's without `XQ_JOB_ID`) makes the job wait for it (note `simLent`), whether
  it came from `-destination` or `--sim`:
  `note simLent: iPhone 17e is lent to #4 by hand, so the job waits for it. If that loan is yours, run inside it (XQ_JOB_ID=4 xq run ...) or give it back (xq sim give 4)`.

  `--sim` always wins over `-destination`. `--sim all` borrows every simulator of this Mac except those in
  `neverUse`, and boots none: for a script that may use any of them. `--no-auto-sim` turns off the reading of
  `-destination`, the check while the job runs (below), and their notes.

  **Found while running.** Every 5 s while an `xq run` job runs, xq looks at the processes under it (the same look
  that measures its CPU and memory). For an `xcodebuild` or `simctl` among them, it reads the exact arguments from
  the kernel (`KERN_PROCARGS2`), since `ps` loses the spaces in `-destination`. An `xcodebuild` with `-destination`
  (read with the same rules as before the start) or a `simctl` command with a simulator's UDID names a simulator the
  job uses. One that the job did not borrow and that is not yours (a loan of the job's own script or shell, whose
  owner or taker is the job's `xq run`, under it or above it, or one named by `XQ_JOB_ID`) is noted once, in the
  job's `notes`:
  - free: it is lent to the job at once, for the rest of the job, and returned when the job ends. Anyone who then
    waits for it waits for the job:
    `[xq] #1 MyApp UI script: note simFound: iPhone 17e is used by xcodebuild -destination in this job, so it is borrowed now, for the rest of the job`;
  - lent to someone else: xq cannot stop a running job, so both use it. It says so, and logs an error in the `sims`
    category; the menu card says `sim conflict`:
    `note simConflict: iPhone 17e is used by simctl in this job but is lent to #4 someone else: both use it now. Next time borrow it before the job starts (xq run --sim "iPhone 17e")`;
  - in `neverUse`:
    `note simNeverLent: iPhone 17e is used by simctl in this job but is never lent (neverUse in the config), so it is not borrowed`.

  This is what helps a script run without `--sim` (the `simUnknown` case): its simulator is borrowed as soon as its
  `xcodebuild` starts, instead of not at all. Borrowing before the start (`--sim`, or `-destination` on the command
  of `xq run` itself) is still better, because a job cannot wait for a simulator once it runs. Turns (`xq take`, the
  MCP tool `take`) run no command, so this does not apply to them; an `xq run` inside a turn is the turn's. A job
  run with `--no-auto-sim` is not checked.

  **Notes.** Every note line on stderr has one shape, `[xq] #N <label>: note <kind>: <text>`, where `#N` is the job,
  or the turn it runs inside. The kinds are camelCase, like the blocker kinds: `simUnknown`, `simHeld`, `simLent`,
  `simNeverLent`, `simNotTaken` (see [Turns without a command](#turns-without-a-command-xq-take)), `simFound` and
  `simConflict`, so scripts and agents can look for them. The job keeps them in `notes` (`[{kind, text}]`) in the state file and in the job JSON
  of the MCP tools `status` and `explain`, and `xq status` prints each as `note <kind>: <text>` under the job.
- **Leases.** `xq run` holds its simulators for the length of the job, and `xq take --sim` for the length of the
  turn. `xq take --sim` leaves out a simulator that is already yours, and so does the MCP tool `take` for one lent
  to a shell above the server (`xq sim take --owner`), since borrowing it again would wait for that loan. The turn
  uses it as it is and keeps the note in its `notes`, which `xq status` shows and the MCP tool `take` lists in its
  answer: `note simHeld: iPhone 17e is already yours (lent to #4 by hand), so the turn uses it as it is`.
  `xq sim take` holds one until `xq sim give`, for `--minutes` (default `leaseMinutes`), or until the process given
  with `--owner` exits (it must be a live process id). Run inside a job or a turn (not an agent's) without
  `--owner`, it keeps the loan for that job: the owner is the job's `xq run`, or the take's owner, so the loan ends
  with the job instead of being left behind for `leaseMinutes`. The MCP tool `sim_take` holds one for the agent's
  process, until `sim_give`, until the agent exits, or for `minutes`. A simulator is lent to one holder at a time.
  `xq sim take` prints the UDID at once, without waiting, in two cases:
  - inside a job or a turn that already borrowed the simulator (found by `XQ_JOB_ID`, or above the shell, also when
    `XQ_JOB_ID` was cleared):
    `[xq] #5 MyApp UI tests: note simHeld: iPhone 17e is already borrowed by #5 MyApp UI tests, so it is used as it is`;
  - when the simulator is already yours, as when a helper script borrows again what its caller took:
    `[xq] #11 by hand: note simHeld: iPhone 17e is already yours, so it is used as it is (it is returned with this loan)`.
- **Lines.** Borrowing without a job (`xq sim take`, `sim_take`) works like a turn, but each simulator has its own
  line, apart from the queue of jobs, so borrowing a free simulator never waits for builds that wait for a slot:
  - a wait gets a number from the same counter as jobs, and the lease keeps it. Waits for one simulator are served
    in that order;
  - between jobs and waits, who came first goes first. A wait with a lower number holds back a later job that needs
    the simulator, which then says `#8 Sketchbook recording waits for simulator iPhone 17e first`. A job that needs
    the simulator (`xq run` with `--sim` or `-destination`, `xq take --sim`, `simulators` in the MCP tool `take`) and
    has a lower number is lent it first, but only when it is the head of the queue and would start if it had the
    simulator: the wait then says `#12 MyApp UI tests (MyApp) needs it and is about to start`. A job that still waits
    for a slot, an admit or a hold does not hold back a wait;
  - lending a booted simulator needs no room, but booting a shut-down one does: it waits while `maxBootedSimulators`
    simulators are booted, and beyond `slots` the policy decides, as for one more job (the agent policy waits for an
    admit, and `xq admit 13` or the menu's **Admit** skips both). See
    [Booting a simulator for a loan](policies.md#booting-a-simulator-for-a-loan);
  - `xq sim take` waits by default and prints `#13 by hand in MyApp: waiting for iPhone 17e (place 2 of 3): <why>`
    when the reason changes (the label is `by hand in <folder>` unless `--label` says otherwise). The place counts
    only the waits for that simulator. `Ctrl-C` gets out of line, and `--no-wait` fails at once instead of waiting
    (`--wait` is still accepted and does nothing). When the simulator is lent, it says
    `#13 by hand in MyApp: borrowed iPhone 17e (iOS 26.2) for 60 min (waited 8 sec). Return it with: xq sim give 13`
    and prints the UDID. `Ctrl-C` while the simulator boots gives the loan back;
  - a wait withdrawn by `xq sim give 13` or the menu's **Cancel** ends its `xq sim take` with exit code 143 and
    `withdrew #13 (given up with xq sim give or the menu)`. It does not get back in line, which it does only when
    its wait was lost, because an older xq rewrote the state (`#13 lost its place in the line for iPhone 17e (an older xq rewrote the state); waiting again as #15`);
  - `sim_take` waits up to `wait` seconds per call (default 60), then answers with its number and place, which are
    kept: see [Simulators for an agent](#simulators-for-an-agent);
  - a wait is dropped when its waiter exits (the `xq sim take` process, or the `xq mcp` server).

  In the state file, waits are kept in `simWaits`, a lease has its number in `id`, and `withdrawn` keeps the last 50
  numbers that were withdrawn, so that their `xq sim take` stops. `xq wait 13` waits until wait or lease 13 ends
  (unless that lease is yours: see [Nothing waits for itself](#nothing-waits-for-itself));
  a plain `xq wait` does not wait for simulator leases, which can last an hour, or for waits to borrow one.
- **Giving back.** `xq sim give <key>` takes the number `xq sim take` printed (`#13`, or `13`), or the simulator. It
  gives back only your own:
  - a lease with no `--owner`, or whose owner is this shell or a process above it (or is gone):
    `returned iPhone 17e (#13 by hand in MyApp)`;
  - a wait of an `xq sim take` run from this shell, which is withdrawn: `withdrew #14 shots (waiting for iPhone 17e)`.
    Given the simulator rather than the number, it withdraws your own wait for it when you hold no loan of it.

  `#13` names only that wait or loan, and so does `13` when a wait or loan has that number. `#7`, or a number shorter
  than 4 digits such as `7`, is never taken for the first characters of a UDID.

  A job's lease is returned when the job ends, and someone else's lease or wait is theirs. Both need `--force`, and
  without it `xq sim give` exits with code 1:

  ```
  [xq] 13 is not borrowed or waited for (see xq sim list)
  [xq] iPhone 17e is borrowed by the job #12 MyApp UI tests; it is returned when the job ends (use --force to give it back anyway)
  [xq] iPhone 17e is lent to #13 shots, not to you (use --force to give it back anyway)
  ```

  The MCP tool `sim_give` returns only simulators borrowed through the agent's own process.
- **Never lent.** A simulator in `neverUse` shows `never lent`. `xq sim take`, `sim_take`, `xq run --sim` and
  `xq take --sim` refuse it (exit code 1), and `xq run` does not borrow it from `-destination` (see above). UDIDs in
  `neverUse` are compared without case. A job or wait that still asks for it, because it was added to `neverUse`
  later, is told `this simulator is never lent (neverUse in the config)`.
- **Booting.** Borrowing a shut-down simulator boots it and waits until it is ready (`--no-boot` skips this, and
  `--sim all` boots none). A job also boots a loan it uses as it is if idle shutdown shut it down while the job waited.
- **Idle shutdown.** The menu bar app shuts down a booted simulator after `idleShutdownMinutes` (default 3) when all
  of these hold:
  - nobody holds it, and no job asked for it (but see waiting jobs below);
  - no process has its UDID on the command line (for example `xcodebuild -destination id=<UDID>`,
    `xcrun simctl io <UDID> recordVideo` or `idb_companion --udid <UDID>`);
  - no app you installed is running inside it, so people who use simulators without xq are not interrupted;
  - it is not listed in `keepBooted`.

  What was already running when the simulator was last given back (a lease ended, or the job that borrowed it ended)
  was left by whoever held it, and does not count: an app left open, or a helper such as `idb_companion` that stays
  for each simulator. What started after that, or while xq never lent the simulator, does. A process named in `watch`
  (an `xcodebuild` outside xq, or a script such as `uitest.sh`) counts whenever it started. An `idb_companion` never
  counts, whenever it started, unless `idleShutdownIgnoresIdb` is `false`.

  With `idleShutdownWhileWaiting` (the default), a simulator that only waiting jobs hold counts down too, so it does
  not stay booted while its job waits in the queue:
  - one a waiting job named (`xq run --sim`, `-destination`, `xq take --sim`) that nobody has been lent yet;
  - a loan without a job (`xq sim take`, `sim_take`) whose holder's waiting job uses it as it is (note `simHeld`).

  Not when a running job names it or uses it. The waiting `xq run`, and the shell or script above it, name the UDID in
  their arguments but do not count. For a loan, apps and helpers its holder started before the job came in were left
  behind and do not count; anything started while the job waits, or anything else that names the simulator (a
  `recordVideo`, a watched `xcodebuild`), keeps it booted. With `idleShutdownWhileWaiting: false`, they stay booted.

  While xq shuts a simulator down it holds it with a lease labeled `xq (idle shutdown)`. A job that uses it, named or
  as a loan, waits until that is done, then boots it again and waits for the boot to finish before its command starts.
  `xq run`, `xq take` and the MCP tool `take` boot the loans they use as they are in the same way (`xq run --no-boot`
  skips that too).

  `xq status` and the menu show the time left before each one is shut down: `free, shutdown in 2 min`, or for a loan
  whose job waits, `lent to #7 shots (ends in 50 min), shutdown in 2 min while its job waits`.

## What runs and what waits: one count

`xq status`, the menu bar app (its header, its icon and its section titles) and the MCP tool `status` count the same
things in the same way. For example, with two jobs running, one job waiting and someone waiting for a simulator:

```
Running: 2
  #1 MyApp build (MyApp)  3 min  pid 4711  Xcode 27.0
      xcodebuild -scheme MyApp build
  #3 Widgets UI tests (Widgets)  1 min  pid 4802  Xcode 27.0  iPhone 17e (uses loan #2)
      Tools/uitest.sh
      note simHeld: iPhone 17e is already yours (lent to #2 Widgets UI sim), so the job uses it as it is
Waiting: 2 (1 job, 1 simulator)
  #4 Sketchbook archive (Sketchbook)  waiting 40 sec  Xcode 27.0
      why: #1 MyApp build (MyApp), #3 Widgets UI tests (Widgets) running (slots: 2)
  #5 Sketchbook screenshots  waiting 12 sec for iPhone 17e
      why: lent to #2 Widgets UI sim
Simulators:
  iPhone 17e (iOS 27.0) D27A0001  booted, lent to #2 Widgets UI sim (ends in 58 min), used by #3 Widgets UI tests, waiting: #5 Sketchbook screenshots
```

- **Running** is the number of running jobs and turns: `Running: 2`, or `Running: none`.
- **Waiting** is everything that waits: the waiting jobs, and the waits to borrow a simulator (`xq sim take`, the MCP
  tool `sim_take`). When a wait for a simulator is among them, the heading says what the number is made of:
  `Waiting: 2 (1 job, 1 simulator)`. With jobs only it is `Waiting: 2`, and with nothing `Waiting: none`. The jobs
  come first, in queue order. The waits for a simulator follow, by number, each with its label, how long it has
  waited, the simulator, its place when others wait for the same one (`(place 2 of 3)`), why it waits, and its admit
  if it has one. The reason reads as `xq sim take` and `sim_take` say it: `lent to #2 Widgets UI sim`,
  `#6 shots waits for it first`, or `booting it waits for room: …`. The simulator's line under **Simulators** still
  says who waits for it.
- **A simulator loan and the job that uses it are one piece of work**, even though each has a number. One UI test
  run is often a loan (the script's `xq sim take`) and a job (its `xq run`). The job's line names the simulator and
  the loan, `iPhone 17e (uses loan #2)`; the simulator's line names the job, `lent to #2 Widgets UI sim, used by #3
  Widgets UI tests` (with `(waiting)` after a job that has not started); and the loan is not counted as one more
  thing. So `Running: 3` means three builds or tests, whatever simulators they borrowed and how. A job uses a loan
  when:
  - it uses it as it is (note `simHeld`): the loan was the caller's when the job came in. A loan of the same
    simulator made later is not that one;
  - or the loan was borrowed inside the running job, and is kept for it: an `xq sim take` in the job's script, or in
    the shell that holds a turn. Not for an agent's turn, whose owner may run other agents too.

  A loan that no job uses stands alone under **Simulators**, as before.
- `xq wait` without a number waits for jobs (and programs outside xq), not for simulators: it says
  `waiting: #1 MyApp build, 1 job waiting`, and ends even while someone waits to borrow a simulator. `xq wait 5`
  waits for that one: `#5 Sketchbook screenshots (waiting for iPhone 17e)`, then `(has iPhone 17e)` once it is lent.
- The menu's header reads `2 running · 2 waiting` and its icon `2+2`, with the same waiting total as its **Waiting**
  section. There, running also counts one more while anything runs outside xq, which has its own section.
- The MCP tool `status` has the numbers in `counts`: `running`, `outside`, `waiting` (which is `waitingJobs` plus
  `waitingSimulators`), `loans` (simulator loans that no job uses) and `loansWithJobs` (those counted with a job).
  See [The MCP server](#the-mcp-server-xq-mcp).

## A short status (`xq status --short`)

`xq status` prints every job's whole command, and an `xcodebuild test` with many `-only-testing:` arguments fills
the screen. `xq status --short` prints the overview only: the machine on one line, then one line per running job or
turn, waiting job or turn, wait to borrow a simulator, simulator loan of its own, and program running outside xq.
Each line has the number, the state, how long, the label, then the simulators and why it waits:

```
Machine: CPU 6.6/10 cores in use, 9.4 avg over 1 min; 12.3/32 GB free; memory normal; thermal normal; no room for one more
#1035  running  12 min  MyApp UI tests    iPhone 17, iPad mini
#1036  waiting   4 min  MyApp unit tests  waits for an admit
#1037  waiting   1 min  Widgets build     behind #1036
#1038  waiting   2 min  Sketchbook demo   for iPhone 17, lent to #1035 MyApp UI tests
#1034  lent     30 min  Sketchbook shots  iPad Air, ends in 30 min, give with xq sim give 1034
-      outside   5 min  xcodebuild        pid 4242
```

- The machine line is made from the status object's fields (`machine.busyCores`, `busyCoresAvg`, `availableGB`,
  `totalGB`, `memoryPressure`, `thermal`, `room.fits`), not from its text, and has no load average. What gave no
  answer in time is named at its end (`no answer in time: processes`).
- A job's simulators are those it borrowed with `--sim` and the loans it uses (`iPhone 17e (loan #470)`). The head
  of the queue says why it waits (`waits for an admit` when it is in `waitingForAdmit`), and the jobs behind it say
  `behind #<head>`. A loan that a job uses is on that job's line, not on a line of its own.
- No commands, no list of simulators, no recent jobs. `xq status` has them.
- In a terminal, each line is cut to the terminal's width instead of wrapping (the cut part is the end of the line).
  Into a pipe or a file (an agent, a script), nothing is cut: cutting there would hide what the line is for.
- `--short` cannot go with `--json` (xq refuses, exit 64): the JSON always has everything. It goes with `--fast`.
- The MCP tool `status` takes `short: true` for the same text. Its structured content stays the whole object.

## Machine-readable status (`xq status --json`)

`xq status --json` writes the same snapshot as `xq status`, as one JSON object on stdout (nothing else goes to
stdout; messages, if any, go to stderr). The MCP tool `status` returns the same object as its structured content
(MCP 2025-06-18), next to the text it has always returned, and declares the top level as its `outputSchema`. Both
are made from the same values as the text, so the JSON and the text cannot disagree. Read fields from the JSON
rather than cutting them out of the text: the wording of the text may change, the field names do not.

`xq history --json` and `xq sim list --json` (and the MCP tools `history` and `sim_list`) write objects of their
own, made of the same parts: a finished job is shaped as in `recent`, and a simulator as in `simulators`.

**Stability.** New fields may be added in any version. Existing fields are not renamed or removed, and do not change
their meaning, within a minor version (and after 1.0, within a major one). `schema` (now `1`) changes only when one
is. Read the fields you know and ignore the others.

**Missing values.** A value that is unknown or does not apply is left out, or is `null`: treat both the same. For
example `machine.busyCores` is `null` when the CPU was not measured, `simulators` is left out when the simulators
were not read (the MCP tool's `simulators: false`), and a running job has no `blocker`. Some values come from
probes (the process table, `simctl`, the CPU measurement, a policy script), which have time limits: `late` names
those that gave no answer in time, and what they would have given is then missing (`busyCores` is `null`) or comes
from the last list xq kept (`simulatorsAsOf`). Lists of things xq does not show today may also come as new keys,
as `waitingForAdmit` did (left out under policies other than `agent`).

Dates are ISO 8601 in UTC (`2026-12-12T09:30:00Z`), durations are whole seconds, sizes are GB and CPU is in cores.
Keys are written in sorted order.

### The status object

| Key | Type | What it is |
|---|---|---|
| `schema` | integer | The shape of this JSON (`1`) |
| `version` | string | The version of xq that wrote it |
| `taken` | date | When the snapshot was taken |
| `installedVersion`, `restartNeeded` | string, boolean | Only from the MCP server: the xq installed now, and whether the server should be restarted because xq was reinstalled since it started |
| `policy`, `config` | string | The policy in use, and the config file in use |
| `slots` | integer | `slots` from the config |
| `slotText` | string | The slots and the policy in words, as on the second line of `xq status` |
| `room` | object | Whether one more job fits now: `fits` (boolean), `reason` (short, as in the menu), `text` (as on the third line of `xq status`) |
| `policyAnswer` | object | What the policy said about the next job: `kind` is `builtin` (the built-in rule decides, or the policy was not asked), `decided` (with `allow` and `reason`) or `failed` (with `error`) |
| `machine` | object | `cores`, `busyCores` (measured; `null` if not), `load1`, `availableGB`, `totalGB`, `memoryPressure` (`normal`, `warning`, `critical`), `thermal` (`normal`, `warm`, `hot`, `very hot`), `buildCores` (used by builds and simulators), `ownCores` (used by xq's jobs), `text` (the first line of `xq status`). The last minute of CPU samples (see [The CPU over the last minute](#the-cpu-over-the-last-minute)): `busyCoresAvg` and `busyCoresPeak` (`null` when the CPU was not sampled), `cpuSamples` and `cpuSeconds` (`0` then), `cpuNearFull`, `efficiencyCores`, `busyEfficiencyCores` and `busyEfficiencyAvg` (`null` on a Mac with one kind of core), `efficiencyFull`, and `notes` (the fact lines under the Machine line of `xq status`, such as `warning: CPU near full for the last minute: …`; empty when there are none) |
| `counts` | object | The numbers of the headings: `running`, `outside`, `waiting` (= `waitingJobs` + `waitingSimulators`), `waitingJobs`, `waitingSimulators`, `loans` (loans that no job uses), `loansWithJobs` (see [What runs and what waits](#what-runs-and-what-waits-one-count)) |
| `running` | array of jobs | Running jobs and turns |
| `waiting` | array of jobs | Waiting jobs and turns in queue order. Each also has `position` (1 is the head) and `blocker` (why it waits: the head's own reason, `ahead` for the others; `null` when it starts at its next check) |
| `simulatorWaits` | array of simulator waits | The waits to borrow a simulator, by number |
| `loans` | array | Simulator loans that no job uses (`counts.loans` of them), by number: `id` (missing for a loan from an older version), `label`, `simulator` (`{name, udid}`), `since`, `seconds` (how long it has been lent), `until` and `endsInSeconds` (when it is treated as given back), `ownerPid`, `agent` (`true` for `sim_take`). A loan that a job uses is in that job's `loans` instead |
| `outside` | array | Watched programs running outside xq: `pid`, `name`, `seconds`, `command` |
| `simulators` | array of simulators | The simulators `xq status` lists (booted, lent, waited for, used outside xq, or named in the settings). Left out when the simulators were not read |
| `recent` | array of finished jobs | The last five finished jobs (MCP: `history`), newest first |
| `late` | array of strings | What gave no answer within its time limit: `cpu`, `processes`, `simulators`, `policy`, `lock` (see [A status on a very busy Mac](#a-status-on-a-very-busy-mac)). Empty when everything answered. With `processes`, `outside` is empty because it is unknown, and `room.fits` is `false` |
| `simulatorsAsOf` | date | Set when `simulators` is the last list xq kept (`simctl` gave no answer in time, or `--fast`), not one made just now: when that list was made. Left out otherwise |
| `waitingForAdmit` | array | Under the `agent` policy, what waits for an admit, in number order, as the line `Waiting for an admit:` lists it: `id`, `kind` (`job`, `turn`, or `boot` for the boot of a shut-down simulator for a loan), `label`, `project` (a job or turn), `simulator` (a boot), `since`, `seconds`, `builtinRuleInSeconds` (with `agentTimeoutSeconds`) and `text`. Left out under another policy (see [Knowing what waits for an admit](policies.md#knowing-what-waits-for-an-admit)) |

**A job** (also what `admit`, `hold`, `release`, `front`, `cancel`, `take`, `give` and `explain` return as `job`):

| Key | Type | What it is |
|---|---|---|
| `id`, `label` | integer, string | Its number and label |
| `project`, `folder` | string | The folder's name, and its path |
| `command` | string | The command line (empty for a turn) |
| `phase` | string | `running` or `waiting` |
| `simulators` | array of strings | The UDIDs of the simulators it holds, or will hold once it starts |
| `solo` | boolean | `--solo` |
| `created`, `started` | date | When it came in, and when it started (left out while it waits) |
| `waitedSeconds`, `runningSeconds` | integer | How long it waited (so far, while it waits), and how long it has run |
| `xqRunPid` | integer | The pid of its `xq run` (a job with a command) |
| `take`, `agentTake`, `ownerPid`, `waiterPid`, `inside`, `until` | | For a turn (`xq take`, the MCP tool `take`): `take: true`; `agentTake: true` for the MCP tool's; the pid of who holds it (`ownerPid`, running) or waits for it (`waiterPid`, waiting); the pids of the `xq run` processes inside an agent's turn; its time limit |
| `xcode` | string | `Xcode 27.0 (Xcode-beta.app)` |
| `allSimulators` | boolean | `true` with `--sim all` |
| `notes` | array | `[{kind, text}]`, such as `simUnknown` and `simHeld` |
| `usage` | object | `cores`, `gb` (now), `avgCores`, `peakGB` |
| `decision` | object | An admit or a hold: `kind` (`admit`, `hold`), `reason` (or `null`), `by`, `at`, `text` (`admitted (MCP): small job`) |
| `loans` | array | The simulator loans it uses, `[{id, label, name, udid}]`: part of this job, not more work |

**A blocker** (why a job or a simulator wait waits): `kind` (`ahead`, `full`, `solo`, `sameProject`,
`sameProjectForeign`, `ramp`, `resources`, `simLeased`, `simWaited`, `policy`, `held`, `booted`, `awaitingAgent`, and
`simulator` for a wait whose simulator is not free; more may come), `text` (the words of `xq status`), and `admitWouldHelp` (it waits only for room, so an admit
would let it past).

**A simulator wait**: `id`, `label`, `since`, `waitedSeconds`, `simulator` (`{name, udid}`), `position` (its place in
that simulator's line), `blocker` (left out when it is lent at its next check), `admitted` and `agent` (`true` when
admitted, and for a wait of the MCP tool `sim_take`), and `decision` (its admit).

**A simulator**: `name`, `os` (`iOS 27.0`), `udid`, `booted`, `status` (the rest of its line in `xq status`:
`booted, lent to #2 Widgets UI sim (ends in 59 min), used by #3 Widgets UI tests`), and when they apply `lease` (who
has it: `label`, `since`, `until`, `id` for an `xq sim take` or `sim_take`, `job` for a job's `--sim`, `ownerPid`,
`agent`, and `usedBy`, the jobs that use the loan), `usedOutsideXq` (`{pid, name}`) and `waiting` (the simulator
waits in its line, shaped as above).

**A finished job**: `id`, `label`, `project`, `result` (`succeeded`, `failed (65)`, `cancelled`, `xq run died`,
`ran out of time`), `exitStatus` (`null` when cancelled), `started`, `ended`, `seconds`, `xcode`, `avgCores`,
`peakGB`, and `policy` (the policy that let it in).

`xq history --json` (MCP `history`) is `{schema, version, jobs}`, the finished jobs oldest first. `xq sim list
--json` (MCP `sim_list`) is `{schema, version, simulators, maxBooted, booted, late, simulatorsAsOf}`: every
simulator, the most that may be booted at once (`null` for no limit), how many are booted, and, as in the status
object, what gave no answer in time and the age of the kept list.

For example, with a running job, a job that uses a loan, a waiting job and a wait for the simulator (cut short):

```json
{
  "counts": { "loans": 0, "loansWithJobs": 1, "outside": 0, "running": 2, "waiting": 2, "waitingJobs": 1, "waitingSimulators": 1 },
  "running": [
    { "id": 1, "label": "MyApp build", "phase": "running", "project": "MyApp", "runningSeconds": 14, "xqRunPid": 4711 },
    { "id": 3, "label": "Widgets UI tests", "phase": "running", "project": "Widgets", "xqRunPid": 4802,
      "loans": [ { "id": 2, "label": "Widgets UI sim", "name": "iPhone 17e", "udid": "D27A0001-0000-4000-8000-000000000001" } ] }
  ],
  "schema": 1,
  "simulatorWaits": [
    { "id": 5, "label": "Sketchbook screenshots", "position": 1, "waitedSeconds": 7,
      "blocker": { "admitWouldHelp": false, "kind": "simulator", "text": "lent to #2 Widgets UI sim" },
      "simulator": { "name": "iPhone 17e", "udid": "D27A0001-0000-4000-8000-000000000001" } }
  ],
  "version": "0.7.0",
  "waiting": [
    { "id": 4, "label": "Sketchbook archive", "phase": "waiting", "position": 1,
      "blocker": { "admitWouldHelp": true, "kind": "full", "text": "#1 MyApp build (MyApp), #3 Widgets UI tests (Widgets) running (slots: 2)" } }
  ]
}
```

## The menu bar app

`xq-menu` shows the same information as `xq status`. `brew services start freddi-kit/xq/xq` starts it now and at login
(it runs `xq-menu` from Homebrew's `opt/xq`), and so does `./install.sh --login` from source, with a LaunchAgent.
After an update, `brew services restart freddi-kit/xq/xq` starts the new one; `./install.sh` restarts the one it
started on its own. While the menu is open it refreshes every 2 s and lists simulators every 15 s. While it is closed,
only the icon needs data. It then refreshes every 10 s (30 s when idle), skips the CPU measurement and the policy
script, and lists simulators only once a minute for idle shutdown. It still adds a sample of the CPU time used since
its last refresh to the [last minute of samples](#the-cpu-over-the-last-minute). While the CPU or the efficiency
cores have been near full for the last minute, the menu shows **CPU full** or **E-cores full** next to memory
pressure and heat. Running times count up on their own, without
redrawing the menu.

The header counts what runs and what waits (`2 running · 2 waiting`), and the icon shows the same numbers (`2+2`).
Waiting is the jobs plus the waits to borrow a simulator, as the **Waiting** section lists them (see
[What runs and what waits](#what-runs-and-what-waits-one-count)). The header also says whether one more job may start
now (**Room for one more** or **Next one waits**), with the reason under the machine's load. Under the built-in rule, when as many jobs run as `maxSlots` (or the automatic limit)
allows, the reason is `2 of at most 2 jobs at once are running`, and `xq status` says
`no room for one more: 2 of at most 2 jobs at once are running`. A job that borrowed no simulator because xq could
not tell which it uses says `sims unknown` on its card. A job that uses a simulator loan shows it on the same card
(`iPhone 17e · loan #2 Widgets UI sim`), so one test run is one card; the loan's **Return** button stays under
**Simulators**, where the simulator says `lent to #2 Widgets UI sim, used by #3 Widgets UI tests`.

Each job has a **Stop** button (running jobs) or a **Cancel** button (waiting jobs). It asks first: **Stop now** (or
**Cancel now**) sends `SIGTERM` to the job's `xq run`, like `xq cancel`, and **Keep** leaves the job alone. **Stop**
on a turn taken without a command takes the turn back and sends no signal. Waiting jobs that are not at the head of
the queue also have **To front**. The first waiting job shows why it waits. When it waits for room (the policy, the
machine, or an agent) or is held, it also has **Admit**, which does the same as `xq admit`. A job that is admitted
or held shows that on its card, with the reason. Long labels, commands and reasons wrap onto more lines instead of
being cut off.

**Waiting** lists the waiting jobs in queue order, then the waits to borrow a simulator (`xq sim take`, `sim_take`),
each on a card with its number, label and how long it has waited, the simulator, its place when others wait for the
same one, and why it waits (for example `lent to #8 Sketchbook recording`, or `booting it waits for room: …`). Each
has a **Cancel** button. A wait that is free to go but waits for room to boot the simulator also has an **Admit**
button, the same as `xq admit` (see [Booting a simulator for a loan](policies.md#booting-a-simulator-for-a-loan)); an
admitted one shows it, as a job does. Under **Simulators**, each simulator also lists who waits for it, in order
(`#14 shots waiting`).

Next to **Policy** and **Config**, the **Sims** chip shows `maxBootedSimulators` (`≤ 4`, or `no limit`) and sets it
for everyone, in the config in use. An agent may change it under the `agent` policy (the MCP tool `sim_limit`); the
chip shows the value either way, and the log says who changed it (`(menu)` or `(MCP)`). A simulator
lent without a job has a **Return** button (a job's simulator is returned when the job ends, so stop the job
instead). Both ask first, like **Stop**: **Keep** or **Return now**, **Keep** or **Cancel now**. They do the same as
`xq sim give --force`, and the log shows them as `(menu)`.

A booted simulator that nobody has borrowed, no job asked for, nobody waits for, and that is not in `keepBooted` has a
**Shut down** button, to shut it down now without waiting for idle shutdown. It asks first (**Keep** or **Shut down
now**), and shuts it down even if apps run inside or something outside xq uses it. While it is lent it has no such
button: return it first. If someone borrows it in the meantime, nothing is shut down. While it shuts down, a loan
labeled `xq (shutting down)` makes anyone who tries to borrow it wait, as idle shutdown does.

The menu bar app is not inside any project, so it shows and changes your own settings in `~/.xq/`. Its **Policy**
menu lists the built-in policies, your scripts and the bundled ones. The **Settings** button in the footer opens a
read-only window with every key of the config in use (see [Configuration](configuration.md#seeing-the-config-in-use)).

Render the menu or the Settings window to an image without opening it (useful for checking the layout):

```sh
xq-menu --render menu.png          # light
xq-menu --render menu-dark.png --dark
xq-menu --render-settings settings.png [--dark]
```

## The MCP server (`xq mcp`)

`xq mcp` lets a coding agent use xq through [MCP](https://modelcontextprotocol.io). The agent starts it as a child
process and talks to it over stdin and stdout. For Claude Code:

```sh
claude mcp add xq -- xq mcp
```

Like every other xq command, it has no daemon behind it. Each tool reads and changes the same `state.json` under the
same lock, and returns quickly: slow work, such as reading the process table or booting a simulator, happens
outside the lock. stdout carries only MCP messages. What the server does is logged in the `mcp` category.

The server runs for the whole agent session, so it can outlive an update. It notices when the `xq` it was started from
is replaced: by `./install.sh`, or by `brew upgrade freddi-kit/xq/xq`, which installs into a new folder under
Homebrew's `Cellar`, so the server follows `<prefix>/opt/xq/bin/xq`. From then on every answer says that xq was
updated, and asks to restart the server (in Claude Code, `/mcp` or a new session), since it may still answer with the
old rules. The tool `status` shows the server's version.

| Tool | Input | What it does |
|---|---|---|
| `status` | `simulators` (default true), `fast` (default false, as `xq status --fast`), `history` (default 5), `short` (default false: the text of `xq status --short`, see [A short status](#a-short-status-xq-status---short); the structured content is unchanged) | What `xq status` shows, as text and as JSON: the structured content is the object of `xq status --json` (see [Machine-readable status](#machine-readable-status-xq-status---json)), with `installedVersion` and `restartNeeded`, and the tool declares it as its `outputSchema`. `counts` has how many run and wait (`running`, `outside`, `waiting` = `waitingJobs` + `waitingSimulators`, `loans`, `loansWithJobs`). `waiting` lists the waiting jobs, and `simulatorWaits` the waits to borrow a simulator: `{id, label, since, waitedSeconds, simulator: {name, udid}, position, blocker: {kind, text, admitWouldHelp}}`, with the blocker as `sim_take` gives it, plus `admitted` and `agent` when they apply. A job that uses a simulator loan has `loans` (`[{id, label, name, udid}]`), and that simulator's `lease` has `usedBy` (the job numbers): the two are one piece of work (see [What runs and what waits](#what-runs-and-what-waits-one-count)). `late` names what gave no answer in time, and under the `agent` policy `waitingForAdmit` lists what waits for an admit (the text then starts with `Waiting for an admit:`) |
| `guide` | none | How to work through xq, in Markdown, the same as `xq guide`. The server's instructions ask agents to read it before their first build or test |
| `explain` | `job` (default: the first waiting job) | Why the job waits now, what it would wait for at the head of the queue, the policy's and the built-in rule's answers, and the `ctx` |
| `wait_for_admit` | `wait` (seconds, 0 to 600, default 60), `cursor` (from the last answer), `all` (default false) | Under the `agent` policy, waits until something of the agent's starts or stops waiting for an admit, until, while something does, a job or turn ends or a simulator is given back, until a job, turn or simulator wait of the agent's that the cursor knew starts, is lent its simulator, ends or leaves the queue (whether or not it ever waited for an admit), or until `wait` passes. One look waits for ps and simctl at most 60 seconds; without their answer, what the state file tells alone (the agent's items that started, ended or left, what else ended or was given back) is still answered with `late: true`, and with nothing to tell the call answers `late: true` at the deadline. Answers with what waits for an admit (`waitingForAdmit`), what else of the agent's waits (`waitingForOther`), what changed (`changes`, each with a `kind`: `noLonger`, `ended`, `returned`, `started`, `lent` or `left`), why it returned (`reason`: `waits`, `changed`, `deadline`, or `policy` under another policy) and the `cursor` for the next call. The same as `xq wait --admit` (see [Knowing what waits for an admit](policies.md#knowing-what-waits-for-an-admit)) |
| `history` | `count` (default 20) | Finished jobs, as `xq history --json` |
| `admit` | `job`, `reason` | Let the job skip the room check (see [Admit and hold](policies.md#admit-and-hold)) |
| `hold` | `job`, `reason` (required) | Keep the job waiting with this reason |
| `release` | `job` | Clear an admit or a hold |
| `front` | `job` | Move a waiting job to the front |
| `cancel` | `job` | Stop a running job or withdraw a waiting one (`SIGTERM` to its `xq run`, like `xq cancel`). A take is taken back without a signal: `took back #1 <label> (a turn: nothing was signalled).`, with no `signal` key in the JSON |
| `take` | `label`, `job`, `simulators` (a list; `["all"]` for every simulator but those in `neverUse`, none booted), `minutes`, `wait` (seconds, 0 to 600, default 60) | Wait for a turn and hold it, and the simulators (booted), without a command, like `xq take`. Returns the job number and the simulators' UDIDs. With `job`, keeps waiting for that turn or returns it |
| `give` | `job` (required) | Give the turn back, and its simulators |
| `sim_list` | | Simulators and who has them, as `xq sim list --json` |
| `sim_take` | `simulator` (not needed with `job`), `job`, `minutes`, `label`, `wait` (seconds, 0 to 600, default 60) | Get in the simulator's line, then borrow it and get its UDID. It is booted if needed. The lease belongs to the agent's process and ends with `sim_give`, when the agent exits, or after `minutes` (default `leaseMinutes`). If it is not lent within `wait` seconds, the answer has `"taken": false`, the number and the place, which are kept. With `job`, keeps waiting for that number or returns the simulator. A simulator in `neverUse`, or one that belongs to a turn taken through this agent's process, is refused at once |
| `sim_give` | `job` or `simulator` | Return a simulator borrowed through this agent's process (`returned`), or stop waiting for one (`withdrew`). One borrowed by a job or by someone else is refused |
| `sim_limit` | `max` (0 for no limit) | `maxBootedSimulators` and how many simulators are booted now. With `max`, sets it for everyone, but only under the `agent` policy; under another policy it is refused, and the person sets it in the menu bar or the config |
| `policy_list`, `policy_use` | `name` | List policies, and choose one in your config file in use, like `xq policy use` |
| `config_list`, `config_use` | `name` | List config files, and switch to one, like `xq config use` |

Under the `agent` policy, the text of `status` starts with what waits for an admit
(`Waiting for an admit: #31 MyApp sample build (2 min)`), before the server's version, and its JSON has the same items
in `waitingForAdmit` (`id`, `kind`: `job`, `turn` or `boot`, `label`, `project` or `simulator`, `since`, `seconds`).
The tool `wait_for_admit` blocks for up to `wait` seconds; Claude Code moves an MCP call that runs longer than 2
minutes to the background and hands over its result when it ends, so a long `wait` does not stop the agent.

Decisions made through MCP are shown as `(MCP)`, for example `admitted (MCP): small job`. In the JSON of `status`, a
job with a command has the pid of its `xq run` in `xqRunPid`. A take has `"take": true`, its time limit in `until`,
and instead of `xqRunPid` either `ownerPid` (running: the shell or agent that holds it) or `waiterPid` (waiting: the
process that waits for it, `xq take` or the MCP server); one made with the MCP tool `take` also has
`"agentTake": true`, and the pids of the `xq run` processes inside it in `inside`. A job's notes are in `notes`
(`[{kind, text}]`, such as `{kind: "simUnknown", text}`; see [Simulators](#simulators)), and a job or take with
`--sim all` has `allSimulators: true`. A simulator's `lease` has `id` (the
number of an `xq sim take` or `sim_take`), `job` (the job that borrowed it with `--sim`), and `agent: true` when it was
borrowed with `sim_take`, and `usedBy` (job numbers) when jobs use the loan; `waiting` lists who waits for it, each
shaped as in `simulatorWaits` of `status` (`id`, `label`, `since`, `position`, `blocker` with `kind`, `text` and
`admitWouldHelp` unless it is lent at its next check, and `admitted: true` once admitted). The blocker's text is
the one `sim_take` gives: a wait for room to boot the simulator reads `booting it waits for room: …`, with the kind
of a job's blocker (`awaitingAgent`, `booted`, `resources` and so on). `xq status` and `xq sim list`
show the same as `lent to #8 Sketchbook recording (ends in 42 min)` and
`waiting: #9 MyApp UI tests, #11 Widgets screenshots`, and a wait that waits for room to boot the simulator with its
reason: `waiting: #9 shots (booting it waits for room: waiting for an agent to admit it (xq admit 9, or the MCP tool admit))`. Simulators that someone waits for are always shown.

Tools that take a job number say what a number that is not a waiting or running job is: a simulator's wait or loan
(`#13 is shots, waiting for the simulator iPhone 17e, not a job (withdraw it with xq sim give 13 or sim_give)`), a
job that has ended (`#12 MyApp tests has already ended: succeeded (see xq history)`), or
`#9 is not in the queue (see xq status)`. The command line says the same.

### Turns for an agent

The server's instructions tell the agent to call `take` before building, testing or running an app through Xcode,
and `give` when done. The owner of the turn is the agent's process (the parent of `xq mcp`), so the turn ends when
the agent exits.

One agent process may run several agents at once, and they share its `xq mcp`: in Claude Code, subagents run their
shell commands under the same process and call the same server. So neither the process tree nor the server tells
which agent holds a turn, and xq does not guess:

- A turn is known by its job number. `take` returns it; `take` with `job` keeps waiting for that turn or returns it;
  `give` needs it. Without `job`, `take` returns the turn of the same process with the same `label`, if there is
  one, and otherwise queues a new one, so each agent should give its own label. A turn with another label is never
  returned, and a turn of another process is refused. The default label tells no agent apart, so without `job` and
  `label`, a second `take` is refused while the first turn is queued or held: it neither hands that turn to another
  agent nor queues a turn that would wait behind the agent's own.
- Commands from the agent's shell are not inside the turn just because they run under the agent's process. An
  `xq run` is inside it only when started with `XQ_JOB_ID` set to the turn's number:

  ```sh
  XQ_JOB_ID=12 xq run --label "MyApp build" -- xcodebuild -scheme MyApp build
  ```

  A plain `xq run` waits in the queue like any other job (and says so, naming the agent turns above it). Only the
  processes of `xq run`s inside the turn count as the turn's: an `xcodebuild` that another agent of the same process
  starts on its own is counted as running outside xq, and the agent process's own CPU is not the turn's.
- For the same reason, a simulator that the agent's process borrowed, or waits for, with `sim_take` is not taken to
  be this turn's. `take` with such a simulator is refused, since the turn would wait for that loan or behind that
  wait:
  `iPhone 17e is lent to #13 screens through this agent's process (sim_take), so a turn with it would wait for that loan. If it is yours, give it back with sim_give job: 13 and take the turn with it; otherwise leave it out, or wait until it is given back`,
  or `iPhone 17e is waited for by #18 screens through this agent's process (sim_take), so a turn with it would wait behind it. If it is yours, withdraw it with sim_give job: 18 and take the turn with it; otherwise leave it out`.
  A simulator lent to a shell above the server with `xq sim take --owner` is used as it is (note `simHeld`).
- Under the `agent` policy, a job beyond `slots` waits until an agent admits it, and that agent may be this one.
  `xq guide` tells agents to run `xq run` in the background, not in a call that blocks them, so that they can check
  `status` and `admit` it.

A tool call must return, so `take` waits at most `wait` seconds. If the turn has not come by then, it answers why the
job waits and where it is in the queue. When the agent's process already holds running turns, the answer adds
` Turns held through this agent's process: #9 MyApp in Xcode. This one may wait for them: if they are yours and done, give them back.`
The place is kept: the server keeps the take moving in the background between calls, and it starts as soon as it may. Calling `take` again with `job` keeps waiting, or returns the turn
once it is held.

### Simulators for an agent

`sim_take` and `sim_give` follow the same rules as `take` and `give`, in the simulator's own line:

- `sim_take` waits at most `wait` seconds. If the simulator is not lent by then, the answer is not an error. It
  says `#8 an agent (MCP) in MyApp waits for iPhone 17e (place 2 of 3): <why>`, and its JSON has the same names as
  that of `take`: `"taken": false`, `job` (`{id, label, phase: "waiting"}`), `position` (the place in the
  simulator's line), `simulators` (`[{name, udid}]`) and `blocker` (`{kind: "simulator", text}`). The place is
  kept, and the server lends the simulator (and boots it) as soon as it is free, even between calls. Calling
  `sim_take` with `job` keeps waiting, or returns the simulator once it is lent: `"taken": true`, `already` (true
  when it was already lent before this call), `job` (`{id, label, phase: "lent", until}`), `simulators`
  (`[{name, udid, os}]`) and `until` (the same as `job.until`, at the top level).
- Without `job`, `sim_take` returns the simulator borrowed or waited for through the agent's process with the same
  `label`, and otherwise gets in line. The default label is `an agent (MCP) in <folder>`, which tells no agent
  apart, so with it a second `sim_take` without `job` is refused while the first waits or is lent. A `job` of another
  process is refused.
- A simulator that belongs to a turn taken through the agent's own process (`simulators` of `take`) is not waited
  for, since waiting would wait for that turn. `sim_take` answers at once with an error that names the turn
  (`iPhone 17e (<UDID>) belongs to the turn #1 <label>, taken through this agent's process`) and says to use the
  simulator as it is if that turn is the agent's own, and otherwise to wait until the turn is given back. A
  simulator that a turn queued through the agent's process asks for is refused the same way, since a loan now would
  make that turn wait:
  `iPhone 17e (<UDID>) is asked for by the turn #2 MyApp in Xcode, queued through this agent's process. If that turn is yours, it gets the simulator when it starts (take with job: 2); otherwise wait until that turn is given back`.
- The lease belongs to the agent's process, and the wait to the `xq mcp` server. Both end when the agent exits.
- `sim_give` takes `job` (stop waiting, or return the lease) or `simulator`. Given `simulator`, it withdraws the
  agent's own wait for it when the agent's process holds no loan of it. It returns only simulators borrowed
  through the agent's own process, and answers `returned iPhone 17e (#13 <label>)` with
  `returned: [{name, udid, id}]`, or `withdrew #14 <label> (waiting for iPhone 17e)` with
  `withdrew: [{id, name, udid}]`. Anything else is refused: a number or simulator that is neither borrowed nor
  waited for (`(see sim_list)`), one borrowed by a job (`give its turn back with give, or wait for the job`), and
  someone else's (`only the one who borrowed it gives it back`). A person can return any with
  `xq sim give --force`.

### Safety

The agent acts with your user account and for everyone on the Mac:

- `cancel` stops any job in the queue, including those of other terminals, people and agents. Their work is lost.
- `give` gives back only turns taken through the agent's own process, one job number at a time; someone else's turn
  can only be taken back with `cancel`. `sim_give` likewise returns only simulators borrowed through the agent's own
  process.
- `policy_use` and `config_use` change the settings for every xq process that uses your config, and the menu bar.
- `hold` can keep the whole queue waiting, because a held job keeps its place.

The tool descriptions tell the agent this, and your MCP client may ask you before each call. Only connect agents you
trust, and keep an eye on `xq log --category mcp`, which records every tool call and its arguments.

## Debugging

xq writes what it does to Apple's unified logging, with the subsystem `io.github.freddi-kit.xq`. There is no log file.

| Category | What is logged |
|---|---|
| `queue` | Jobs enqueued, waiting (and why), admitted, held, released, moved to the front, started (and which policy let them in), finished, withdrawn and cancelled; signals |
| `tidy` | Clean-up of dead jobs and stale leases, and entries kept because the process was still alive |
| `sims` | Simulators lent and returned, waits for them and withdrawals, booted and shut down, and idle shutdown. Waits, withdrawals and returns are notices, with who did it: `(xq sim give)`, `(menu)`, `(MCP)`, `(Ctrl-C)`, `(--no-wait)` |
| `policy` | Each answer of a policy script, how long it took, and failures |
| `usage` | The CPU and memory of each running job, every 5 s |
| `menu` | How long each refresh of the menu bar app took |
| `cli` | Every `[xq]` message the command line shows you (failures as errors), and at debug level each line of a command's result |
| `mcp` | The MCP server (`xq mcp`): when a client connects and leaves, and every tool call with its arguments and how long it took |
| `probes` | What a status asked the Mac: each probe that gave no answer within its time limit (notices), and how long each took (debug) |

Entries include job labels, folders and command lines in plain text.

To read the log:

```sh
xq log                         # the last hour
xq log --last 10m              # the last 10 minutes (s, m, h, d, or "boot")
xq log -f                      # new entries as they come (Ctrl-C to stop)
xq log -f --category tidy      # only one category
```

`xq log` runs `/usr/bin/log` for you. You can also run it yourself, or use Console.app (search for
`subsystem:io.github.freddi-kit.xq`, and turn on **Include Info Messages** and **Include Debug Messages** in the
**Action** menu):

```sh
log stream --predicate 'subsystem == "io.github.freddi-kit.xq"' --level debug
log show --predicate 'subsystem == "io.github.freddi-kit.xq"' --last 1h --info --debug
```

Notices and errors are kept on disk. Info and debug entries (waiting, CPU samples, policy answers, menu refreshes)
are kept in memory only, so they are gone after a while, and debug entries may only be recorded while a
`log stream` (or `xq log -f`) is running. To keep them on disk too:

```sh
sudo log config --subsystem io.github.freddi-kit.xq --mode "level:debug,persist:debug"
sudo log config --subsystem io.github.freddi-kit.xq --reset    # back to the default
```

### A status on a very busy Mac

To show a status, xq asks the Mac four things: a CPU sample (half a second), `ps`, `xcrun simctl list`, and the
policy script if one is set; then it takes the lock of the state to tidy it. With a load average in the hundreds,
`ps` alone sometimes took 5 to 23 seconds (it usually takes 0.1 to 0.3 s), so each of these has a time limit, and the
CPU sample, `ps` and `simctl` run side by side. `xq status`, the MCP tools `status` and `sim_list`, `xq sim list` and
the menu bar app answer within a few seconds whatever happens (about 7 at worst), and say what they could not learn in time:

| Gave no answer in time | Limit | What the status shows |
|---|---|---|
| The CPU sample | 2 s | `Machine: CPU unknown (took too long), load …` |
| `ps` | 3 s | `room for one more: unknown (ps took too long)` and `Running outside xq: unknown (ps took too long)`. Nothing is tidied, since nothing is known to be dead |
| `simctl` | 4 s | The last list xq kept, with its age: `Simulators (as of 42 sec ago, simctl took too long):` |
| The policy script | 2 s | The built-in rule, with `policy failed: no answer within 2 s`. The script cannot be stopped; it is not asked again until it ends |
| The lock of the state | 1 s | The state as it is, not tidied |

`xq status --json`, `xq sim list --json` and the MCP tools `status` and `sim_list` name them in `late` (`cpu`,
`processes`, `simulators`, `policy`, `lock`) and give the age of the kept list in `simulatorsAsOf` (see
[Machine-readable status](#machine-readable-status-xq-status---json)); `xq sim list` says it on stderr. A command that runs out of time is killed.
`xq status --fast` (MCP: `fast`) skips the CPU sample, `simctl` and the policy script, and shows the kept list.

The kept list is `last-simulators.json` in the state folder: every status that lists simulators writes it. It is only
shown. Nothing that decides goes through these limits or reads that list: starting a job, lending, booting and
shutting down a simulator, tidying from `xq run`, `xq wait`, `xq sim tidy` and the MCP tool `explain` wait for
real answers from `ps` and `simctl`, as before, and a job is dropped only when `kill(pid, 0)` agrees that its
`xq run` is gone. `xq log --category probes` shows which probe was late.

Other useful commands:

- `xq status` shows why the next job is waiting, and whether the policy failed.
- `xq policy check [name]` prints the `ctx` a policy gets and its answer (`wait: <why>` when it says no).
- `xq config` shows your config file, the project's, and the result in use in the current folder.
