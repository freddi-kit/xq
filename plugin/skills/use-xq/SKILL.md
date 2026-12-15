---
name: use-xq
description: Build, test and use iOS simulators through xq, the build queue and simulator lender shared by every project, terminal and agent on this Mac. Use before running xcodebuild or a UI test script, before building, testing or running an app with Xcode's MCP tools (BuildProject, RunAllTests, RunSomeTests, RunProject, device interaction), before borrowing a simulator (screenshots, recordings), and when an xq job or simulator wait asks for an admit.
---

# Working through xq

xq keeps its own guide, which matches the installed version. Read it before your first build or test in a session,
and follow it:

- with the xq MCP tools: call the tool `guide`;
- otherwise: run `xq guide`.

In short:

- Run xcodebuild and test scripts with `xq run --label "<project> <what>" -- <command>`. It borrows the simulators
  that xcodebuild's `-destination` names; for a script, or when it prints `note simUnknown:`, name them with `--sim`.
  Under the agent policy, run it in the background so that you can admit it.
- Around work in Xcode or with Xcode's MCP tools, `take` a turn with a label of your own, keep its job number, and
  `give` it back with `job: <number>` as soon as you are done. Subagents share one xq MCP server, so the number is
  what tells turns apart: a shell command runs inside your turn only as `XQ_JOB_ID=<number> xq run -- ...`.
- To use a simulator without building, borrow it with `sim_take` (or `xq sim take`) and return it with `sim_give`
  (or `xq sim give`). Never use a simulator that xq says is lent to someone else.
- When `take` or `sim_take` answers that it still waits, that is not an error: call it again with `job: <number>`.
  Under the agent policy, booting a shut-down simulator beyond `slots` waits for an admit (`blocker.kind` is
  `awaitingAgent`): you may admit your own wait with `admit` once `explain` or `status` shows the Mac has room.
- When you read `status`, count pieces of work, not numbers. A simulator loan and the job that uses it are one
  (`uses loan #<number>` on the job, `used by #<number>` on the simulator), and `Waiting` counts the jobs plus the
  waits to borrow a simulator. Read fields from the structured content of `status` (or `xq status --json` in a
  script), not from its text: the JSON's field names are stable, the wording of the text is not. For a quick look,
  `status` with `short: true` (`xq status --short`) gives one line per job, wait and loan, without the commands.
- Change only your own jobs and waits. `admit`, `hold`, `release`, `front` and `cancel` act on everyone's queue: use
  them on others only when the person you work for asks. `policy_use`, `config_use` and `sim_limit` (the most
  simulators booted at once) change settings for everyone: only when asked, or for `sim_limit` when the Mac is
  clearly short of memory.
- If xq is missing or does not work, tell the user instead of going around it.
