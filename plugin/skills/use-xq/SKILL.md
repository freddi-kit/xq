---
name: use-xq
description: Build, test and use iOS simulators through xq, the build queue shared by every project, terminal and agent on this Mac. Use before running xcodebuild or a UI test script, before building, testing or running an app with Xcode's MCP tools (BuildProject, RunAllTests, RunSomeTests, RunProject, device interaction), and before borrowing a simulator.
---

# Working through xq

Many projects and agents share this Mac's CPU, memory and simulators. xq puts heavy work in one first-come,
first-served queue and lends each simulator to one job at a time. Work that skips xq slows down or breaks everyone
else's, so go through it every time. The xq MCP tools (status, take, give, explain, sim_take and the rest) and the
`xq` command do the same things; use whichever you have.

## Commands: xq run

Run xcodebuild (build, test, archive) and test scripts through `xq run`:

```sh
xq run --label "MyApp tests" --sim "iPhone 17e" -- \
  xcodebuild -scheme MyApp -destination "id=$XQ_SIM_UDID" test
xq run --label "MyApp UI tests" -- Tools/uitest.sh "iPhone 17e"
```

- Give a label that says which project and what (`"<project> <what>"`). Others see it.
- `--sim` borrows simulators for the job (booted first); the command gets their UDIDs in `XQ_SIM_UDID` and
  `XQ_SIM_UDIDS`. Repeat it for more.
- xq waits for the turn by itself. Do not poll with pgrep or sleep; to wait for other work, use `xq wait`.

## Xcode and Xcode's MCP tools: take, then give

Xcode builds, tests and runs apps inside Xcode.app, so xq cannot see that work. Hold a turn around it:

1. **status** to see the queue and the simulators.
2. **take**, with a `label` and the `simulators` you will use. If the answer says the turn waits, your place is
   kept: call take again to keep waiting. Calling take while you hold a turn returns that turn.
3. Point Xcode at the simulator you took (XcodeListRunDestinations, XcodeSwitchRunDestination), so it does not use
   one lent to someone else.
4. Build, test, run and interact. While you hold the turn, `xq run` from this session starts at once, so several
   commands in a row need only one turn.
5. **give** as soon as the work is done, also when it failed or you stop to wait for the user. Take again later.

Without the MCP tools, from a shell: `xq take --label "MyApp in Xcode" --sim "iPhone 17e" --owner $PPID`, and
`xq give <number>` when done. Pass a process that lives as long as the work as `--owner` (in Claude Code's shell,
`$PPID` is the agent); the default, the calling shell, ends at once in an agent's shell and returns the turn.

A turn also ends when its owner exits or after `minutes` (default 60), so a forgotten one does not hold the queue
forever; do not rely on that.

## Simulators by hand

To use a simulator without building (screenshots, recordings, device interaction with an app already installed),
borrow it with **sim_take** (or `xq sim take "<name>" --label "<what>"`) and return it with **sim_give**
(`xq sim give "<name>"`). Never use a simulator that xq says is lent to someone else.

## Rules

- Change only your own jobs. admit, hold, release, front and cancel act on everyone's queue; use them for other
  jobs only when the user asks.
- Under the `agent` policy, a job beyond `slots` (your take too) waits until someone admits it. Look with
  **explain** first, then **admit** it if the Mac has room.
- policy_use and config_use change the settings for everyone: only when the user asks.
- If xq is missing or does not work, tell the user. Do not run xcodebuild or use simulators without it.
