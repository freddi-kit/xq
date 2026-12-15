# Changelog

All notable changes to this project are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- **Rules that admit by themselves under the `agent` policy** (#39). `policyOptions.autoAdmit` holds rules written by
  a person or an agent, such as
  `{ "label": "MyApp UI test", "minAvailableGB": 10, "maxMemoryPressure": "normal", "maxThermal": "fair", "maxRunning": 4 }`.
  Where the `agent` policy waits for an admit (beyond `slots`, before `agentTimeoutSeconds`), the first rule that
  matches admits the job, the turn or the boot of a simulator for a loan. A rule checks only what it names, among
  values xq already measures: the label (prefix), the project, the kind (`job`, `turn`, `boot`), free memory, memory
  pressure, thermal state, how many run (as `slots` count them) and how long ago the last one started. xq has no rules
  of its own and no defaults: without rules nothing changes, and whatever no rule matches waits for an admit as
  before. A rule that cannot be read (an unknown key, a wrong value) never matches. The admit is recorded as any admit
  is, `admitted (rule: MyApp UI test): 12.3 GB free, memory pressure normal, thermal normal, 2 running`, in
  `xq status`, the log and the history (policy `agent (rule: MyApp UI test)`), and `wait_for_admit` and
  `xq wait --admit` report it in the `started` and `lent` changes. `explain` and `xq policy check` say which rule
  matches or why none does, and `xq status` counts the rules. Other policies never read them. See
  [Rules that admit by themselves](docs/policies.md#rules-that-admit-by-themselves-autoadmit).
- The menu bar's Settings window shows `policyOptions` as written (it always showed `none`).

## [0.8.1] - 2026-12-13

### Fixed
- **xq no longer writes over a state file it cannot read.** A state file with a value this xq does not know (one
  that a newer xq wrote, read by an older `xq mcp` or `xq run` still running) was taken as an empty state, and the
  next change wrote that over it: the queue, the loans, the history and the job numbers were lost. Now nothing is
  written, and the command says which file and value it could not read. The status shows an empty queue meanwhile.
- **Changing one setting no longer drops the others when the config file is not valid JSON.** `xq policy use`, the
  menu's Policy and Sims choosers, the MCP tools `policy_use` and `sim_limit`, and `xq config set` read the file, set
  their key and wrote it back; a file that did not parse (a comma missing while it was edited by hand) was taken as
  empty, so only that key was left. Now they refuse and name the file.
- **A `ps` that gives no list no longer means that nothing runs.** On a Mac out of processes or memory, `ps` may not
  start or may end without its list. xq took that as an empty process table, so idle shutdown could shut down a
  simulator in use outside xq, a simulator in use outside xq could be lent, and a job could start beside an
  `xcodebuild` running outside xq. Now a list must include the asking xq itself; `ps` is asked up to three times,
  then the table counts as unknown: jobs and loans wait for a list, idle shutdown skips that round, Shut down by hand
  is refused, and a status names `ps` as late (so `xq sim tidy` shuts nothing down).
- **`wait_for_admit` and `xq wait --admit` now tell when something of the caller's starts, ends or leaves.** A job
  admitted from the menu within a couple of seconds, while `ps` was slow, was never seen waiting for an admit by the
  agent's wait: it started and ended, and `wait_for_admit` said nothing until its deadline, call after call
  (`Nothing changed` or late). Likewise, after an admit, the end of the build was not told, because nothing of the
  caller's waited for an admit any more. Now the call also returns (`reason: changed`, first line
  `Something of yours started, ended or left.`) when a job, turn or wait to borrow a simulator of the caller's
  (everyone's with `all` / `--all`) that the cursor knew started, was lent its simulator, ended, or left the queue
  without running, whether or not it ever waited for an admit, and whether or not anything waits for one now. Items
  of the caller's that appear during the call are followed too. New kinds in `changes`: `started`
  (`#2 MyApp sample build started (admitted (menu))`), `lent` (`#5 Sketchbook screenshots: iPhone 17e is lent to it`)
  and `left` (`#3 Sketchbook build left the queue: cancelled`); an end is `ended` as before. The cursor has a sixth
  part, the caller's items and whether each ran or waited (`...;AAAA1111;30r,31w`); cursors from 0.8.0 still work.
  xq still only reports facts, and never returns because the Mac has room.
- `xq wait --admit` without `--timeout` no longer misses everything behind a `ps` that never answers (before, it
  waited for that `ps` with no limit). One look waits for
  `ps` and `simctl` at most 60 seconds (and never past the deadline). Without their answer, what the state file and
  the process tree tell alone (the caller's items that started, ended or left, and what else ended or was given back)
  is still answered, with `late: true`; with nothing to tell, the call answers `late: true` at its deadline, as before.

## [0.8.0] - 2026-12-12

### Changed
- **One count of what runs and waits, everywhere** (#27). `xq status` lists the waits to borrow a simulator
  (`xq sim take`, the MCP tool `sim_take`) under **Waiting** too, after the jobs: each with its number, label, how long
  it has waited, the simulator, its place when others wait for the same one, and why it waits
  (`#5 Sketchbook screenshots  waiting 12 sec for iPhone 17e`, then `why: lent to #2 Widgets UI sim`). The headings
  carry the numbers: `Running: 2` and `Waiting: 2 (1 job, 1 simulator)` (`Waiting: 2` with jobs only; `none` as
  before). The menu bar app's header and icon use the same total, so the header no longer reads `1 waiting` above
  two cards, and the icon counts a lone wait for a simulator (`0+1`).
- **A simulator loan and the job that uses it show as one piece of work.** One UI test run is often two numbers: a
  loan (the script's `xq sim take`) and a job (its `xq run`, which uses the loan as it is, note `simHeld`). The job's
  line in `xq status` now names the simulator and the loan, `iPhone 17e (uses loan #2)`; the simulator's line names
  the job, `lent to #2 Widgets UI sim, used by #3 Widgets UI tests`; and the menu shows the loan on the job's card.
  A loan borrowed inside a running job (an `xq sim take` in its script) is shown the same way. So `Running: 3`
  means three builds or tests.
- `xq wait` without a number says `1 job waiting` instead of `1 waiting`: it waits for jobs, not for waits to borrow a
  simulator, as before.
- The MCP tools give one wording for why a wait for a simulator waits: a simulator's `waiting` entries (in `status`
  and `sim_list`) now have the blocker text `sim_take` gives (`booting it waits for room: …`), `admitWouldHelp`,
  `position`, `waitedSeconds` and `simulator`.

### Fixed
- **`xq status` answers within a few seconds, however busy the Mac is.** On a Mac with a load average in the hundreds
  it sometimes took minutes (`ps` alone took up to 23 s). The CPU sample, `ps`, `simctl`, a policy script and the
  lock of the state now each have a time limit, and the first three run side by side. What gave no answer in time
  is said in its place: `CPU unknown (took too long)`, `room for one more: unknown (ps took too long)`,
  `Simulators (as of 42 sec ago, simctl took too long):` with the last list xq kept. The same for the MCP tools
  `status` and `sim_list`, `xq sim list` and the menu bar app. Decisions (starting jobs, lending and shutting down
  simulators, tidying) still wait for real answers. See
  [A status on a very busy Mac](docs/how-it-works.md#a-status-on-a-very-busy-mac).
- The CPU value no longer goes missing on a very busy Mac: it is measured from each core's counters, which the
  kernel keeps current, rather than a summary it refreshes only now and then.
- The menu bar app and `xq mcp` no longer pile up `ps` on a very busy Mac. When `ps` hung for minutes, each status
  that ran out of time left its `ps` behind (62 at once from one menu bar app). A status for display now waits for
  the `ps` already running in the same process instead of starting another, and still gives up at its time limit.
- xq no longer spins at full CPU when it is started in a folder that was deleted. Looking for a project's `.xq`
  climbed `..`, `../..`, ... forever; now there is simply no project folder.

### Added
- **Machine-readable status** (#28). `xq status --json` writes the same snapshot as `xq status` as one JSON object on
  stdout: the machine, the slots and the policy's answer (`policyAnswer`), running and waiting jobs (with why they
  wait, admits and holds, simulators and loans), the waits to borrow a simulator, simulators, the counts and recent
  jobs. The field names are stable and documented in
  [docs/how-it-works.md](docs/how-it-works.md#machine-readable-status-xq-status---json); `schema` (now `1`) changes
  only when a field is renamed or removed. It is built from the same values as the text, so the two cannot disagree.
  The MCP tool `status` returns the same object as its structured content (with `installedVersion` and
  `restartNeeded`), next to the text, and declares an `outputSchema`. `xq history --json` and `xq sim list --json`
  write the same shapes as the MCP tools `history` and `sim_list`.
- The MCP tool `status` has `counts` (`running`, `outside`, `waiting`, `waitingJobs`, `waitingSimulators`, `loans`,
  `loansWithJobs`) and `simulatorWaits` (the waits to borrow a simulator, as listed under **Waiting**). A job that uses
  a simulator loan has `loans`, and that simulator's `lease` has `usedBy`.
- `xq guide` (and the MCP tool `guide`) has a short section on reading the status: count pieces of work, not numbers.
- **The CPU over the last minute** (#26). One 0.5 s sample swings a lot on a busy Mac, and could look low while the
  Mac was saturated. `xq status` and the MCP tool `explain` now show the average and the peak over the last minute
  next to it (`CPU 6.6/10 cores in use now, 9.4 avg over 1 min (peak 9.9, 31 samples over 1 min)`), and a plain
  warning when it has stayed near full: `warning: CPU near full for the last minute`, with the load average as context
  only. On Apple silicon they also say `E-cores full for the last minute` when the efficiency cores have been near
  full, which the whole-Mac figure hides. Every xq that samples the CPU, and the menu bar app at each refresh, adds to
  `cpu-samples.json` in the state folder. The MCP tool `status` and `xq status --json` (in `machine`, with the lines
  in `notes`; `schema` stays `1`) and `ctx.machine` (policy scripts, `explain`) gain `busyCoresAvg`, `busyCoresPeak`,
  `cpuSamples`, `cpuSeconds`, `cpuNearFull`, `efficiencyCores`, `busyEfficiencyCores`, `busyEfficiencyAvg` and
  `efficiencyFull`. The built-in policies still decide by the sample taken at that moment, and still leave the load
  average out. See [The CPU over the last minute](docs/how-it-works.md#the-cpu-over-the-last-minute).
- `xq status --fast` and `fast` of the MCP tool `status`: no CPU sample, `simctl` or policy script; the last list of
  simulators is shown with its age.
- `xq status --json`, `xq sim list --json` and the MCP tools `status` and `sim_list` name what gave no answer in
  time in `late`, and the age of the kept list of simulators in `simulatorsAsOf` (new keys; `schema` stays `1`).
- The log category `probes`.
- **Telling an agent what waits for an admit** (agent policy only). xq does not decide when to admit: it reports what
  waits for an admit and what changed, and the agent (or the person) decides.
  - The MCP tool `wait_for_admit` (`wait` up to 600 seconds, `cursor`, `all`) and `xq wait --admit` (`--cursor`,
    `--follow`, `--owner`, `--all`, `--timeout`) block until something of the caller's starts waiting for an admit (a
    job or turn at the head of the queue, or the boot of a simulator for a loan), until something of the caller's
    stops waiting for one, until, while something of the caller's waits for one, a job or turn ends or a simulator is
    given back, or until the deadline (kept on a busy Mac: when ps or simctl gives no answer in time, it returns then
    with `late`). The answer lists
    what waits for an admit, what else of the caller's waits and why, what changed, and a cursor for the next call,
    so the same picture is not answered twice. The caller's items are those started under its agent's process (the
    first process above it that is not a shell); one whose shell has exited is listed as `owner unknown`.
  - `xq status` and the MCP tool `status` start with `Waiting for an admit: ...`; `xq status --json` and the MCP
    tool's JSON have the same items in `waitingForAdmit` (a new key, left out under other policies; `schema` stays `1`).
  - The menu bar marks jobs, turns and simulator waits that wait for an admit (**Needs an admit**) and counts them in
    its header.
  - A waiting `xq run`, `xq take` or `xq sim take` says again every 3 minutes that it waits for an admit, for how long,
    and how to admit it.
  - `xq guide`, the MCP server's instructions and the tool descriptions describe the loop: start the work, wait,
    read `explain` and `status`, then admit, hold, or wait again.

## [0.7.0] - 2026-12-11

### Changed
- **Idle shutdown counts down for simulators that only waiting jobs hold.** A simulator that a waiting job named
  (`xq run --sim`, `-destination`, `xq take --sim`) and nobody has been lent yet, or a loan without a job
  (`xq sim take`, `sim_take`) whose holder's waiting job uses it as it is (note `simHeld`), stayed booted for as long
  as the job waited. It is now shut down after `idleShutdownMinutes` like an unused one, unless a running job names
  it or uses it. The waiting `xq run` and the shell or script above it, which name the UDID in their arguments, do
  not keep it booted; for a loan, neither do apps and helpers its holder started before the job came in. Anything
  started while the job waits, or anything else that names the simulator, still does, and so does `keepBooted`.
  Set `idleShutdownWhileWaiting` to `false` for the old behavior.
- A job that uses a simulator xq is shutting down, named or as a loan, waits until that is done, then boots it and
  waits for the boot to finish before its command starts. `xq run`, `xq take` and the MCP tool `take` boot the loans
  they use as they are too; `xq run --no-boot` skips those as well.

### Added
- The config key `idleShutdownWhileWaiting` (default `true`).
- `xq status`, `xq sim list`, `xq sim idle` and the menu bar show the countdown for a loan whose job waits:
  `lent to #7 shots (ends in 50 min), shutdown in 2 min while its job waits`.
- **A Settings window in the menu bar app.** The menu's **Settings** button (next to **Quit**) opens a read-only
  window that names the config file in use and its path, with **Open** and **Finder**, and lists every key with its
  value, default and meaning, in the groups of docs/configuration.md. Values that differ from the default are orange;
  keys xq does not know (a typo, or a key of another version) are listed apart, since xq ignores them. The window
  follows the file while it is open. `xq-menu --render-settings image.png [--dark]` renders it to an image.

### Fixed
- The menu no longer runs off the bottom of the screen when it holds many jobs or simulators: its sections scroll,
  and the header and the footer stay in view.

## [0.6.0] - 2026-12-10

### Changed
- **Booting a simulator for a loan asks the policy.** `xq sim take` and the MCP tool `sim_take` lent a free
  simulator and booted it without looking at the machine. Lending a booted one still needs no room, but booting a
  shut-down one is now let in like one more job: while fewer than `slots` jobs run it boots at once, and beyond
  `slots` the policy decides. `cores` and `sims` check the machine with a simulator's estimate (1 core, 2 GB) and
  wait for the last job, or the last simulator booted for a loan, to ramp up; `agent` waits for an admit (with
  `agentTimeoutSeconds`); a script is asked with `ctx.job.kind` set to `"simulator"` (a job's is `"job"`).
  `xq sim take --no-boot` skips the check. The descriptions of the `agent` policy (`xq status`, the menu bar,
  `xq policy list`) now say that it admits each simulator to boot for a loan too. The wait says why, for example
  `booting it waits for room: waiting for an agent to admit it (xq admit 13, or the MCP tool admit)`, and
  `sim_take` gives the reason's kind in `blocker.kind`.
- The Claude Code plugin's skill `use-xq` matches xq as it is now: a short list of the essentials before the guide is
  read, with simulator waits that need an admit under the `agent` policy, `sim_take` / `sim_give`, and `sim_limit`
  among the settings that change things for everyone.

### Added
- **`maxBootedSimulators`: at most this many simulators booted at once.** Beyond it, booting one for a loan
  (`xq sim take`, `sim_take`) waits until one shuts down: `4 of at most 4 simulators are booted (maxBootedSimulators)`.
  Every booted simulator counts, also those of jobs and those booted outside xq, and one lent to boot that is still
  booting. It holds under every policy; an admit skips it. Unset, there is no limit.
- The menu bar's **Sims** chip, next to **Policy**, shows `maxBootedSimulators` and sets it for everyone. The new
  MCP tool `sim_limit` reads it, and sets it under the `agent` policy only; the log says who changed it. `xq status`
  says `at most 4 simulators booted`, and `sim_list` gives `maxBooted` and `booted`.
- The menu bar's **Waiting** section lists the waits to borrow a simulator too, after the waiting jobs, each on a
  card with the simulator, its place, why it waits, **Admit** (when it waits only for room to boot it) and **Cancel**.
- `xq admit`, the MCP tool `admit` and the menu bar admit a wait to borrow a simulator by its number, so that it
  boots the simulator without the room check. As for a job, the admit is refused while the simulator is lent or
  someone waits for it first.
- `xq status`, `xq sim list` and the MCP tools `status` and `sim_list` show why each wait for a simulator waits
  (`blocker` and `admitted` for each entry in `waiting`).
- **Coverage in CI.** CI builds and tests with `--enable-code-coverage`, then `scripts/coverage.py --min 93` prints
  the line coverage per target and per file (`Sources/XQCore` and `Sources/xq`) into the job summary, and fails when
  the total is below 93 %. New tests run the built `xq` in a scratch `XQ_HOME` with fake simulators; line coverage
  went from 72.3 % to 96.3 % (237 tests in 43 suites).

### Fixed
- `xq policy check` with a built-in policy said `wait: <why>` for a waiting job that had been admitted. It now says
  `one more fits`, since an admitted job starts at its next check. The rule alone answers only when nothing waits.

## [0.5.0] - 2026-12-10

### Changed
- `./install.sh` is for building from source. It refuses to run while xq is installed with Homebrew, since two copies
  would fight over the menu bar and the `PATH`, and says how to update (`brew upgrade freddi-kit/xq/xq`) or remove
  that one first. It finds it by Homebrew's `opt/xq/bin/xq-menu`, so the unrelated `xq` of homebrew-core does not
  count. It never writes over a link that Homebrew made, and `./uninstall.sh` keeps such links (for example with
  `PREFIX=/opt/homebrew`); `./uninstall.sh` also says when a Homebrew xq is still there. `./uninstall.sh` removes
  only what `./install.sh` put there: `bin/xq`, `bin/xq-menu` and `share/xq/policies`, and `share/xq` itself only
  when nothing else is left in it. The README no longer
  suggests `PREFIX=/opt/homebrew ./install.sh`: to switch to Homebrew, run `./uninstall.sh`, then `brew install`.
- A running `xq mcp` also notices a Homebrew upgrade, which installs into a new keg: it follows
  `<prefix>/opt/xq/bin/xq`, and asks to be restarted, as it already did after `./install.sh`.
- The README's screenshots of the menu were retaken: two running jobs, one waiting job, a wait for a simulator, a
  free simulator with **Shut down**, machine load and recent history.
- **Idle shutdown also ignores processes outside the simulator left by whoever held it.** A process with the
  simulator's UDID in its arguments kept it booted whenever it started, so a helper that stays for each simulator,
  such as `idb_companion --udid <UDID>` (left by idb and tools built on it), kept every simulator it had touched
  booted for good. Like an app inside, such a process now counts only if it started after the simulator was last
  given back, or if xq never lent the simulator. A process named in `watch` (an `xcodebuild` outside xq, or a script
  such as `uitest.sh`) still counts whenever it started.

### Added
- `idleShutdownIgnoresIdb` in the config (default `true`): idle shutdown ignores every `idb_companion`, whenever it
  started and whether or not xq lent the simulator, since idb leaves one running for each simulator it has touched.
  With `false`, an `idb_companion` counts like any other process that names the simulator (see above).
- The menu has a **Shut down** button for each booted simulator that nobody has borrowed, no job asked for, nobody
  waits for, and that is not in `keepBooted`. It asks first (**Keep** or **Shut down now**) and shuts the simulator
  down at once, even with apps running inside. A lent simulator has no such button, and one borrowed in the meantime
  is not shut down.
- **Prebuilt binaries.** From 0.5.0, each GitHub release carries `xq-<version>-macos-arm64.tar.gz` (and its
  `.sha256`), built for Apple silicon by GitHub Actions (`.github/workflows/release.yml`, on the standard `macos-26`
  runner) when the release is published. It holds `bin/xq`, `bin/xq-menu`, `share/xq/policies/`, `LICENSE`,
  `README.md` and `CHANGELOG.md`. The binaries need macOS 14 or later. The same run makes a Homebrew bottle
  (`xq-<version>.arm64_sonoma.bottle.tar.gz`), pours and tests it, and attaches it with the formula (`xq.rb`) for
  the tap. The build runs with a read-only token; only the job that attaches the files to a published release may
  write. A pull request that changes the workflow or `packaging/` builds the same files as an artifact.
- **Homebrew.** Install with `brew install freddi-kit/xq/xq` (the tap `freddi-kit/homebrew-xq`). It pours the
  bottle, so no compiler or Command Line Tools are needed. Start the menu bar app now and at login with
  `brew services start freddi-kit/xq/xq` (it runs `xq-menu` from Homebrew's `opt/xq`). Update with
  `brew upgrade freddi-kit/xq/xq` and `brew services restart freddi-kit/xq/xq`, then restart the `xq mcp` server in
  your agent. Remove with `brew services stop freddi-kit/xq/xq` and `brew uninstall freddi-kit/xq/xq`; `~/.xq/` and
  `~/Library/Application Support/xq/` are kept. Always give the full name: homebrew-core has an unrelated `xq`, and
  the two cannot be installed together. The bundled policies go to Homebrew's `share/xq/policies`, which xq finds
  next to its `bin` folder, as before. On an Intel Mac, build from source with `./install.sh`.

## [0.4.1] - 2026-12-09

### Changed
- **Idle shutdown ignores apps left running by the job that held the simulator.** An installed app running inside a
  simulator used to keep it booted for good, so a simulator that a UI test or an agent left with its app open was
  never shut down. xq now notes when each simulator is given back (a lease ends or is returned, or the job that
  borrowed it ends), in `returned.json` next to `state.json`, and an app that was already running then does not
  count. An app started after that, or in a simulator xq never lent, still keeps it booted. A simulator given back
  before this version has no such note, so its apps still count until it is lent once more.

## [0.4.0] - 2026-12-09

### Added
- **`xq run` borrows the simulators that xcodebuild's `-destination` names**, without `--sim`: by `id=`, or by
  `name=` with `OS=` (the newest OS without it). Several `-destination` flags borrow several, the
  `-destination=<spec>` form works too, and `xcrun` or `env` may come before `xcodebuild`. It says
  `#12 MyApp UI tests: borrows iPhone 17e from -destination (--no-auto-sim borrows none)`. Generic destinations
  (`generic/platform=iOS Simulator`), macOS, devices, and an `xcodebuild` without `-destination` that runs no tests
  borrow nothing, and say nothing.
- **Notes.** `xq run` tells about the simulators it borrows, or does not, in lines of one shape on stderr:
  `[xq] #N <label>: note <kind>: <text>`, where `#N` is the job, or the turn it runs inside. The kinds are camelCase,
  like the blocker kinds, so that scripts and agents can look for them:
  - `simUnknown`: xq cannot tell which simulators the command uses, and borrows none:
    `note simUnknown: uitest.sh is not xcodebuild, so xq cannot tell which simulators it uses and borrows none. If it uses one, run it with --sim "<name or UDID>" (or --sim all); --no-auto-sim hides this note`.
    That happens for a command that is not `xcodebuild` (a script, fastlane), for `xcodebuild test` or
    `test-without-building` without `-destination` (`xcodebuild runs tests without -destination`), and for a
    `-destination` that names no simulator of this Mac. The menu card says `sims unknown`;
  - `simHeld`: the simulator is already yours, or already borrowed by the job or turn the command runs inside, and
    is used as it is (see below);
  - `simLent`: a simulator in `-destination` or `--sim` is lent to someone else, so the job waits for it:
    `note simLent: iPhone 17e is lent to #4 by hand, so the job waits for it. If that loan is yours, run inside it (XQ_JOB_ID=4 xq run ...) or give it back (xq sim give 4)`;
  - `simNeverLent`: a simulator in `-destination` is in `neverUse`, so it is not borrowed;
  - `simNotTaken`: inside a job or a turn, a simulator that it did not borrow is used without being borrowed (not an
    error):
    `note simNotTaken: iPhone 17e is not one of this job's simulators, so it is used without being borrowed (borrow it for the job: xq run --sim "iPhone 17e")`,
    or, inside a turn,
    `note simNotTaken: iPhone 17e is not one of this turn's simulators, so it is used without being borrowed (take the turn with it: xq take --sim "iPhone 17e")`.

  The job keeps its notes as `notes: [{kind, text}]` in `state.json` and in the job JSON of the MCP tools `status`
  and `explain`, and `xq status` prints each as `note <kind>: <text>` under the job.
- **A simulator that is already yours is used as it is.** A loan without a job is yours when `XQ_JOB_ID` names its
  number (`XQ_JOB_ID=13 xq run -- xcodebuild -scheme MyApp test`), when its owner (`xq sim take --owner`) is this
  shell or a process above it, or when its taker is: the shell that ran `xq sim take`, kept in the new field `taker`
  of leases and simulator waits in `state.json`, so a loan taken without `--owner` is still that shell's. An agent's loan (`sim_take`) is yours
  only through `XQ_JOB_ID`, since one agent process may run several agents. When a simulator that `xq run` would
  borrow (from `-destination` or `--sim`) is yours, the job does not borrow it again, which would wait for that loan:
  `note simHeld: iPhone 17e is already yours (lent to #4 by hand), so the job uses it as it is`, and the command
  still gets it in `XQ_SIM_UDID` and `XQ_SIM_UDIDS`. The same note says `turn` for `xq take --sim` and `command`
  inside a job or a turn. Inside a job or a turn that borrowed it:
  `note simHeld: iPhone 17e is already borrowed by this job, so the command uses it as it is` (or `this turn`).
- `xq run --sim all` borrows every simulator of this Mac except those in `neverUse`, and boots none: for a script
  that may use any simulator. `--sim` always overrides what `-destination` says. The job JSON then has
  `allSimulators: true`.
- `xq run --no-auto-sim` neither reads `-destination` nor watches the running job for simulators, and does not
  print `note simUnknown`.
- `xq take --sim all` and `simulators: ["all"]` in the MCP tool `take` hold every simulator but those in `neverUse`,
  and boot none.
- `xq take --no-wait` fails at once (exit code 1) if the turn cannot start now:
  `the turn cannot start now: <why>`.
- **Simulators found while a job runs.** Every 5 s while an `xq run` job runs, xq looks at the processes under it.
  For an `xcodebuild` or `simctl` among them, it reads the exact arguments from the kernel (`ps` loses the spaces in
  `-destination`). An `xcodebuild` with `-destination` (read as before the start: `id=`, `name=`, `OS=`) or a
  `simctl` command with a simulator's UDID names a simulator the job uses. One that the job did not borrow and that
  is not yours (a loan of the job's own script or shell, or one named by `XQ_JOB_ID`) is noted once, in the job's
  `notes`:
  - free: it is lent to the job at once, for the rest of the job, and returned when the job ends:
    `[xq] #1 MyApp UI script: note simFound: iPhone 17e is used by xcodebuild -destination in this job, so it is borrowed now, for the rest of the job`;
  - lent to someone else: xq cannot stop a running job, so it says so, and logs an error in the `sims` category:
    `note simConflict: iPhone 17e is used by simctl in this job but is lent to #4 someone else: both use it now. Next time borrow it before the job starts (xq run --sim "iPhone 17e")`.
    The menu card of such a job says `sim conflict`;
  - in `neverUse`:
    `note simNeverLent: iPhone 17e is used by simctl in this job but is never lent (neverUse in the config), so it is not borrowed`.

  So a script run with `xq run` without `--sim` (the `simUnknown` case) borrows its simulator as soon as its
  `xcodebuild` starts, instead of not at all. Borrowing before the start (`--sim`, or `-destination` on the command
  of `xq run` itself) is still better, since a running job cannot wait for a simulator. Turns (`xq take`, the MCP
  tool `take`) run no command, so this does not apply to them; an `xq run` inside a turn is the turn's.
  `--no-auto-sim` turns this check off too: it now means "Do not borrow the simulators xq finds the command using
  (from -destination, or while it runs), and do not note it when xq cannot tell".

### Changed
- Simulators borrowed without a job (`xq sim take`, the MCP tool `sim_take`) work like turns. Each simulator has its
  own line, apart from the queue of jobs, so borrowing a free simulator never waits for builds that wait for a slot.
  A wait gets a number from the same counter as jobs, and waits for one simulator are served in that order. A wait
  with a lower number holds back a later job (`#8 Sketchbook recording waits for simulator iPhone 17e first`). A job
  that needs the simulator (`--sim`, `-destination`, or `simulators` in the MCP tool `take`) and has a lower number
  goes first only when it is the head of the queue and would start if it had the simulator
  (`#12 MyApp UI tests (MyApp) needs it and is about to start`); a job that still waits for a slot, an admit or a
  hold does not hold back the wait. A lease keeps its number. A wait is dropped when its waiter (the `xq sim take`
  process, or the `xq mcp` server) exits.
- A simulator is found the same way everywhere (`--sim` of `xq run` and `xq take`, `xq sim take`, `xq sim give`, and
  the MCP tools `take`, `sim_take` and `sim_give`): by name (the newest OS wins if several share it), by UDID, or by
  the first characters of a UDID (at least 4, naming only one simulator), such as the 8 that `xq status` shows.
  `xq run`, `xq take` and the MCP tool `take` also take `all`. They fail with the same messages:
  `no such simulator: X (see xq sim list)` (`(see sim_list)` in the MCP tools) and
  `iPhone 17e (1A2B3C4D) is never lent (neverUse in the config)`, which the MCP tool `sim_take` now says too. For
  `xq sim give` and `sim_give`, a number such as `7` or `#7` is never taken for the first characters of a UDID.
- `xq sim take` waits in the simulator's line by default, prints
  `#13 by hand in MyApp: waiting for iPhone 17e (place 2 of 3): <why>` when the reason changes (the place counts only
  the waits for that simulator, as does `position` of `sim_take`), and leaves the line on `Ctrl-C`, also while the simulator boots (the loan is given
  back). `--no-wait` fails at once instead, as `xq sim take` without `--wait` did before; `--wait` is still
  accepted and does nothing. **A script or an agent's shell that ran `xq sim take` without `--wait` now waits
  instead of failing.** When lent, it says
  `#13 by hand in MyApp: borrowed iPhone 17e (iOS 26.2) for 60 min (waited 8 sec). Return it with: xq sim give 13`.
  The default label is `by hand in <folder>`. `--owner` must be a live process id (`Keep it while this process
  runs`; without it, the loan lasts until you give it back or the minutes end). Inside a job or a turn that
  already borrowed the simulator (`XQ_JOB_ID`, or a shell holding `xq take --sim`), it prints the UDID at once. A
  wait withdrawn by `xq sim give 13` or the menu's **Cancel** exits with code 143 and
  `withdrew #13 (given up with xq sim give or the menu)`, instead of getting back in line; `state.json` keeps the
  last 50 withdrawn numbers in `withdrawn` for this.
- `xq sim give <key> [--force]` takes the number `xq sim take` printed (`#13`, or `13`) or the simulator. **It gives
  back only your own**: a loan with no `--owner`, or whose owner is this shell or a process above it, and a wait of
  an `xq sim take` run from this shell (it is withdrawn). Given the simulator, it withdraws your own wait for it when
  you hold no loan of it; the MCP tool `sim_give` with `simulator` does the same. A job's loan (returned when the job
  ends) and someone else's loan or wait need `--force`. A refusal exits with code 1.
- **`xq give [N]` gives back only your own turn**: one held by this shell or a process above it, or one that still
  waits and was started from this shell. Someone else's turn (another shell, an agent's MCP turn, or one still waiting
  in another terminal) needs `--force`. A simulator is given back with `xq sim give`.
- `xq take` labels a turn `by hand in <folder>` by default (was `taken by hand in <folder>`).
- **The number of `xq wait` is now an argument**: `xq wait 12` or `xq wait '#12'` (`--job` still works). It waits for
  that job or turn, or for that simulator wait and loan, to end. Without a number, simulator loans do not count, since
  they can last an hour.
- A number that is not a job in the queue is named for what it is, by `xq cancel`, `admit`, `hold`, `release`,
  `front`, `give` and the MCP tools: a simulator's wait or loan
  (`#13 is shots, waiting for the simulator iPhone 17e, not a job (withdraw it with xq sim give 13 or sim_give)`),
  a finished job (`#12 MyApp tests has already ended: succeeded (see xq history)`), or
  `#9 is not in the queue (see xq status)` (was `does not exist`).
- Messages use a colon instead of a dash, and say where a job is in the queue:
  `#12 MyApp tests: waiting (place 2 of 3): <why>`, `#12 MyApp tests: done, succeeded  3 min`,
  `the policy failed: <why> (using the built-in rule)`, `waiting: ...` from `xq wait`, and `wait: <why>` from
  `xq policy check`. `xq front`, `admit`, `hold` and `release` name the job and its place, for example
  `moved #12 MyApp tests to the front of the queue (place 1 of 3)`.
- Time left reads the same everywhere: `lent to #13 shots (ends in 42 min)` (was `(42 min left)`), `(20 sec left)`
  for the start-up pause, and `or the built-in rule decides in 1 min` under the `agent` policy. A simulator in
  `neverUse` shows `never lent` (was `never used`), and its blocker reads
  `this simulator is never lent (neverUse in the config)`.
- `xq status`, `xq sim list` and the MCP tools `status` and `sim_list` show who waits for each simulator
  (`waiting: #9 MyApp UI tests, #11 Widgets screenshots`). Simulators that someone waits for are always shown. A
  running turn shows `owner pid N`. In the state file, waits are kept in `simWaits`, and a lease has its number in
  `id`.
- MCP JSON. **A job has `xqRunPid` only when it has a command**; a running turn has `ownerPid` (the shell or agent
  that holds it) and a waiting one `waiterPid` (the `xq take` or the MCP server that waits for it). A simulator's
  `lease` has `id` (the number of an `xq sim take` or `sim_take`), `job` (the job that borrowed it with `--sim`) and
  `agent`, and `waiting` lists `id`, `label` and `since`.
- The MCP tool `sim_take` keeps the agent's place between calls, and the server lends (and boots) the simulator as
  soon as it is free, even between calls. It has a new argument `job`: keep waiting for that number, or get the
  simulator back. **Its answer is shaped like that of `take`**: `taken`, `already` (when lent), `job`
  (`{id, label, phase, until}`, phase `waiting` or `lent`), `position` (the place in the simulator's line, while
  waiting), `simulators` (`[{name, udid, os}]`, replacing the top-level `name`, `udid` and `os`), `until` (at the top
  level too, once lent), and
  `blocker` (`{kind: "simulator", text}`, was a string). The lease belongs to the agent's process: it ends with
  `sim_give`, when the agent exits, or after `minutes`. Without `job`, `sim_take` returns the simulator borrowed or
  waited for through the same process with the same `label`; with the default label (now
  `an agent (MCP) in <folder>`), a second `sim_take` is refused while the first waits or is lent. A `job` of another
  process is refused.
- The MCP tool `sim_give` takes `job` (withdraw a wait, or return a lease) or `simulator`, and returns only
  simulators borrowed through the agent's own process. **It no longer returns one borrowed by someone else**; a
  person can use `xq sim give --force`. It answers `returned: [{name, udid, id}]` or `withdrew: [{id, name, udid}]`.
- The menu bar app lists who waits for each simulator (`#14 shots waiting`), with a **Cancel** button. A simulator's
  **Return** and a wait's **Cancel** ask first (**Keep** / **Return now**, **Keep** / **Cancel now**), like **Stop**.
  Both do what `xq sim give --force` does, and are logged as `(menu)`.
- Simulator waits, withdrawals and returns are logged at notice level in the `sims` category, with who did it
  (`(xq sim give)`, `(menu)`, `(MCP)`, `(Ctrl-C)`, `(--no-wait)`).

### Fixed
- `admit` (the command, the MCP tool and the menu's button) let a job past the room check while someone who came
  earlier waited for one of its simulators, so the job still could not start. It is now refused
  (`#12 MyApp UI tests uses iPhone 17e, which #11 shots waits for first. Admit it once the simulator is free (see xq sim list).`).
- The MCP tool `sim_take` on a simulator of a turn taken through the agent's own process waited for that turn. It now
  answers at once with an error that names the turn.
- The MCP tool `cancel` on a turn said it sent `SIGTERM`. It now answers
  `took back #1 <label> (a turn: nothing was signalled).`, without the `signal` key.
- `xq status` showed a turn's pid as `pid -`.
- `xq run --sim` and `xq take --sim` on a simulator in `neverUse` exited with code 2 instead of 1.
- UDIDs in `neverUse` are compared without case everywhere (`--sim`, `xq sim take`, `sim_take`, `xq status`), not
  only when a job starts.
- Under the built-in rule, while as many jobs ran as `maxSlots` (or the automatic limit) allows, the menu's header
  and `xq status` did not say so. `xq status` now says
  `no room for one more: 2 of at most 2 jobs at once are running`, and the menu says **Next one waits** with
  `2 of at most 2 jobs at once are running`.
- **xq never makes a process wait for what it, or a process above it, already holds**; such a wait never ended:
  - `xq run` inside a job runs right away also when `XQ_JOB_ID` was cleared (a script that used `env -i`): xq sees
    that the job's `xq run` is above it, and says `inside #1 outer, running without waiting` as before.
  - `xq take` inside a job or a turn (`XQ_JOB_ID`, or one above the shell) fails at once with exit code 1:
    `inside #1 outer, which already has a turn: run the work here without xq take (a new turn would wait for that one)`.
    A second `xq take` for the same owner still prints the number of the turn it holds.
  - A job is no longer held behind a waiting job that waits for a simulator lent to this job's own script or shell
    (owner or taker above the job's `xq run`), when this job does not need that simulator. Before, a script that held
    a simulator and queued its own job behind someone else's job waiting for that simulator waited until the loan ran
    out (60 min), and then both used it. Nobody shares a simulator this way.
  - `xq wait` inside a job or a turn fails at once with exit code 1:
    `inside #1 outer: waiting for the queue to empty would wait for this job too, which never ends while this runs (give the number of the job to wait for: xq wait <number>)`;
    `xq wait` with the number of that job or turn says the same without the part in parentheses. `xq wait N` also
    fails when N waits for that job or turn, itself or through the jobs it waits behind (the same DerivedData, a
    `--solo` job, only this job holding the slots, a simulator lent to this job or to a loan of yours):
    `#16 waits for #15 outer, which this shell runs inside: waiting for it would never end while this runs`. For a
    loan of yours:
    `#1 MyApp script is yours (this shell's, or named by XQ_JOB_ID): waiting for it would never end (return it with xq sim give 1)`.
    With an agent's turn held above the shell, `xq wait` (or `xq wait` with that turn's number) fails:
    `#12 <label> is an agent's turn held above this shell, and the queue waits until it is given back. If it is yours, give it back first (the MCP tool give); otherwise wait for one job: xq wait <number>`.
  - `xq sim take` of a simulator that is already yours (a helper script borrowing again) prints the UDID at once and
    `[xq] #11 by hand: note simHeld: iPhone 17e is already yours, so it is used as it is (it is returned with this loan)`.
    Inside a job that borrowed it, also without `XQ_JOB_ID`:
    `[xq] #5 MyApp UI tests: note simHeld: iPhone 17e is already borrowed by #5 MyApp UI tests, so it is used as it is`.
  - `xq sim take` inside a job or a turn (not an agent's), without `--owner`, keeps the loan for that job (its owner
    is the job's `xq run`, or the take's owner), so it ends with the job instead of being left behind for
    `leaseMinutes`.
  - `xq sim take` of a simulator that an agent's turn above the shell holds says
    `#12 <label> is an agent's turn held above this shell, and it has iPhone 17e; this waits for it. If that turn is yours, use it as it is: XQ_JOB_ID=12 xq sim take "iPhone 17e" prints it at once`.
  - `xq take --sim` does not borrow again a simulator that is already yours, nor does the MCP tool `take` one lent
    to a shell above the server (`xq sim take --owner`), which would wait for that loan. The turn uses it as it is
    and keeps `note simHeld: iPhone 17e is already yours (lent to #4 by hand), so the turn uses it as it is` in its
    notes (`xq status`, `notes` in the MCP JSON); the answer of the MCP tool `take` lists the note lines.
  - The MCP tool `take` refuses a simulator lent or waited for through the agent's own process with `sim_take`,
    since the turn would wait for that loan or that wait:
    `iPhone 17e is lent to #13 screens through this agent's process (sim_take), so a turn with it would wait for that loan. If it is yours, give it back with sim_give job: 13 and take the turn with it; otherwise leave it out, or wait until it is given back`
    and
    `iPhone 17e is waited for by #18 screens through this agent's process (sim_take), so a turn with it would wait behind it. If it is yours, withdraw it with sim_give job: 18 and take the turn with it; otherwise leave it out`.
  - An `xq run` nested in an ordinary job notes the simulators it uses (`simHeld` or `simNotTaken`), as one inside
    a turn does.
  - The MCP tool `sim_take` refuses a simulator that a turn queued through the agent's process asks for:
    `iPhone 17e (<udid>) is asked for by the turn #2 MyApp in Xcode, queued through this agent's process. If that turn is yours, it gets the simulator when it starts (take with job: 2); otherwise wait until that turn is given back`.
  - When the agent's process holds running turns, the waiting answer of the MCP tool `take` adds
    ` Turns held through this agent's process: #9 MyApp in Xcode. This one may wait for them: if they are yours and done, give them back.`

  - When `ps` leaves a process out, xq asks the kernel for its parent, so these checks still find what is above a
    process.

  Where xq cannot tell that a loan is yours (another shell's, or an agent's without `XQ_JOB_ID`), it still waits,
  and says so (`note simLent`).
- `xq guide` tells agents to run `xq run` in the background under the `agent` policy, so that they can admit their
  own job.
- The example in `xq run --help` and `xq guide`, `-destination id=$XQ_SIM_UDID`, did not work: the shell expands
  `$XQ_SIM_UDID` before xq sets it. The examples now use `-destination "platform=iOS Simulator,name=iPhone 17e"`,
  and `--sim` for a script.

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
