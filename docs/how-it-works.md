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

1. **Enqueue.** `xq run` adds a job with its label, folder, command, borrowed simulators and Xcode.
2. **Wait.** Until its turn comes, the job polls the state:
   - The head of the queue reads the process table and asks the policy every 2 s.
   - Every job behind it only reads the state file every 3 s, so many waiting jobs cost almost nothing.
   - A policy script is asked *before* the lock is taken, so a slow one never blocks other xq processes.
3. **Start.** Under the lock, xq checks everything again:
   - queue order;
   - a hold (`xq hold`, or the MCP tool `hold`);
   - DerivedData conflicts;
   - `--solo`;
   - the policy, beyond `slots` (skipped for an admitted job);
   - simulator leases.

   If all of them pass, the job starts. Borrowed simulators are booted if needed. The command runs with `nice`
   (10 by default) and with `DEVELOPER_DIR` set to the chosen Xcode.
4. **Run.** Every 5 s xq measures the job's CPU and memory: the command, its descendants, and the apps inside its
   simulators. Memory is each process's physical footprint, as in Activity Monitor, so shared simulator pages are
   not counted many times.
5. **Finish.** xq records the exit status, duration, average cores, peak memory and the policy in the history, and
   returns the simulators. `xq run` exits with the command's own exit code.

Signals (`Ctrl-C`, `SIGTERM`, `SIGHUP`) sent to `xq run` are forwarded to the command and all its descendants. A job
that is still waiting is withdrawn instead.

## Turns without a command (`xq take`)

Some work cannot be wrapped in `xq run`: building, testing and running an app in Xcode, by hand or by an agent
through Xcode's MCP tools (`BuildProject`, `RunAllTests`, `RunSomeTests`, `RunProject`, device interaction). Xcode
does it inside Xcode.app and never starts `xcodebuild`, so the queue would not see it. A *take* is a job without a
command that holds a turn for such work:

1. **Wait.** `xq take` (or the MCP tool `take`) adds a job and waits for it exactly like `xq run`: the same queue,
   the same policy, the same admit and hold. Under the `agent` policy, a take beyond `slots` waits for an admit like
   any other job. `Ctrl-C` while it waits withdraws it.
2. **Hold.** When its turn comes, it holds one slot and its simulators (booted, unless `--no-boot`) and prints the job
   number. From then on the turn belongs to its *owner*: the process given with `--owner`, by default the parent of
   `xq take` (usually your shell). In a script, pass `--owner $$`.
3. **Work inside it.** Commands run under the owner of an `xq take` are inside the turn, and so is an `xq run`
   started with `XQ_JOB_ID` set to the take's number (the only way into a turn taken with the MCP tool `take`; see
   [Turns for an agent](#turns-for-an-agent)):
   - such an `xq run` starts at once (it says `inside #7`), with `XQ_JOB_ID` set to the take's number and the
     take's simulators in `XQ_SIM_UDID` and `XQ_SIM_UDIDS`. An `xq run --sim` that names a simulator the take did not
     borrow is refused. While it runs, its pid is kept in the take's `inside` list;
   - an `xcodebuild` there is not counted again as a program running outside xq.
4. **End.** The turn ends with whichever comes first:
   - `xq give [N]` (without a number, the turn held by this shell or one of its parents). The history records it as
     succeeded;
   - the owner exits. The next xq call cleans it up and records it as succeeded;
   - its time limit, `--minutes` (default `leaseMinutes`). The history records it as `ran out of time`.

`xq status` shows a running take as `a turn taken without a command (give it back with xq give 7), ends in 42 min`,
and the menu card says `turn taken, ends in 42 min`. `xq cancel`, the MCP tool `cancel` and the menu's **Stop** take
the turn back without sending any signal, since its pid is the owner (a shell or an agent). `xq cancel --kill` never
kills anything for a take.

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
an `xq run` in a take's `inside` list whose process is gone.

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

## Simulators

- **Leases.** `xq run --sim` holds simulators for the length of the job, and `xq take --sim` for the length of the
  turn. `xq sim take` holds one for `--minutes`,
  or until the process given with `--owner` exits. A simulator is lent to one holder at a time; others wait with
  `--wait` or get an error. The MCP tool `sim_take` waits up to `wait` seconds per call (default 60). A job that holds a simulator can `xq sim take` it again from inside and gets its UDID
  straight away.
- **Booting.** Borrowing a shut-down simulator boots it and waits until it is ready (`--no-boot` skips this).
- **Idle shutdown.** The menu bar app shuts down a booted simulator after `idleShutdownMinutes` (default 3) when all
  of these hold:
  - nobody holds it, and no job (waiting or running) asked for it;
  - no process has its UDID on the command line (for example `xcodebuild -destination id=<UDID>` or
    `xcrun simctl io <UDID> recordVideo`);
  - no app you installed is running inside it, so people who use simulators without xq are not interrupted;
  - it is not listed in `keepBooted`.

  `xq status` and the menu show the time left before each one is shut down.

## The menu bar app

`xq-menu` shows the same information as `xq status`. While the menu is open it refreshes every 2 s and lists
simulators every 15 s. While it is closed, only the icon needs data. It then refreshes every 10 s (30 s when idle),
skips the CPU measurement and the policy script, and lists simulators only once a minute for idle shutdown. Running
times count up on their own, without redrawing the menu.

Each job has a **Stop** button (running jobs) or a **Cancel** button (waiting jobs). It asks first: **Stop now** (or
**Cancel now**) sends `SIGTERM` to the job's `xq run`, like `xq cancel`, and **Keep** leaves the job alone. **Stop**
on a turn taken without a command takes the turn back and sends no signal. Waiting
jobs that are not at the head of the queue also have **To front**. The first waiting job shows why it waits. When
it waits for room (the policy, the machine, or an agent) or is held, it also has **Admit**, which does the same as
`xq admit`. A job that is admitted or held shows that on its card, with the reason. Long labels, commands and reasons
wrap onto more lines instead of being cut off.

The menu bar app is not inside any project, so it shows and changes your own settings in `~/.xq/`. Its **Policy**
menu lists the built-in policies, your scripts and the bundled ones.

Render the menu to an image without opening it (useful for checking the layout):

```sh
xq-menu --render menu.png          # light
xq-menu --render menu-dark.png --dark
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

| Tool | Input | What it does |
|---|---|---|
| `status` | `simulators` (default true), `history` (default 5) | What `xq status` shows, as text and as JSON |
| `guide` | none | How to work through xq, in Markdown, the same as `xq guide`. The server's instructions ask agents to read it before their first build or test |
| `explain` | `job` (default: the first waiting job) | Why the job waits now, what it would wait for at the head of the queue, the policy's and the built-in rule's answers, and the `ctx` |
| `history` | `count` (default 20) | Finished jobs |
| `admit` | `job`, `reason` | Let the job skip the room check (see [Admit and hold](policies.md#admit-and-hold)) |
| `hold` | `job`, `reason` (required) | Keep the job waiting with this reason |
| `release` | `job` | Clear an admit or a hold |
| `front` | `job` | Move a waiting job to the front |
| `cancel` | `job` | Stop a running job or withdraw a waiting one (`SIGTERM` to its `xq run`, like `xq cancel`). A take is taken back without a signal |
| `take` | `label`, `job`, `simulators` (a list), `minutes`, `wait` (seconds, 0 to 600, default 60) | Wait for a turn and hold it, and the simulators (booted), without a command, like `xq take`. Returns the job number and the simulators' UDIDs. With `job`, keeps waiting for that turn or returns it |
| `give` | `job` (required) | Give the turn back, and its simulators |
| `sim_list` | | Simulators and who has them |
| `sim_take` | `simulator`, `minutes`, `label`, `wait` (seconds, 0 to 600, default 60) | Borrow a simulator and get its UDID. It is booted if needed. The lease belongs to no process and ends after `minutes` (default `leaseMinutes`). If someone else has it, waits up to `wait` seconds; if it is still not free, the answer has `"taken": false` and who has it (no place is kept), so call it again to keep waiting |
| `sim_give` | `simulator` | Return it (not one a running job borrowed) |
| `policy_list`, `policy_use` | `name` | List policies, and choose one in your config file in use, like `xq policy use` |
| `config_list`, `config_use` | `name` | List config files, and switch to one, like `xq config use` |

Decisions made through MCP are shown as `(MCP)`, for example `admitted (MCP): small job`. In the JSON of `status`, a
take has `"take": true` and its time limit in `until`; one made with the MCP tool `take` also has `"agentTake": true`,
and the pids of the `xq run` processes inside it in `inside`.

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

A tool call must return, so `take` waits at most `wait` seconds. If the turn has not come by then, it answers why the
job waits and where it is in the queue. The place is kept: the server keeps the take moving in the background
between calls, and it starts as soon as it may. Calling `take` again with `job` keeps waiting, or returns the turn
once it is held.

### Safety

The agent acts with your user account and for everyone on the Mac:

- `cancel` stops any job in the queue, including those of other terminals, people and agents. Their work is lost.
- `give` gives back only turns taken through the agent's own process, one job number at a time; someone else's turn
  can only be taken back with `cancel`.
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
| `sims` | Simulators lent and returned, booted and shut down, and idle shutdown |
| `policy` | Each answer of a policy script, how long it took, and failures |
| `usage` | The CPU and memory of each running job, every 5 s |
| `menu` | How long each refresh of the menu bar app took |
| `cli` | Every `[xq]` message the command line shows you (failures as errors), and at debug level each line of a command's result |
| `mcp` | The MCP server (`xq mcp`): when a client connects and leaves, and every tool call with its arguments and how long it took |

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

Other useful commands:

- `xq status` shows why the next job is waiting, and whether the policy failed.
- `xq policy check [name]` prints the `ctx` a policy gets and its answer.
- `xq config` shows your config file, the project's, and the result in use in the current folder.
