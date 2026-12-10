---
name: use-xq
description: Build, test and use iOS simulators through xq, the build queue shared by every project, terminal and agent on this Mac. Use before running xcodebuild or a UI test script, before building, testing or running an app with Xcode's MCP tools (BuildProject, RunAllTests, RunSomeTests, RunProject, device interaction), and before borrowing a simulator.
---

# Working through xq

xq keeps its own guide, which matches the installed version. Read it before your first build or test in a session,
and follow it:

- with the xq MCP tools: call the tool `guide`;
- otherwise: run `xq guide`.

In short: run commands with `xq run` (it borrows the simulators that xcodebuild's `-destination` names; for a
script, or when it prints `note simUnknown:`, name them with `--sim`; under the agent policy, run it in the
background so you can admit it); around work in Xcode or with Xcode's MCP tools, `take` a turn and `give` it back
as soon as you are done; change only your own jobs. Subagents share one xq MCP server, so a turn is known by its job
number: give `take` a label of your own, keep the number, run shell commands inside the turn with
`XQ_JOB_ID=<number> xq run -- ...`, and call `give` with `job: <number>`. When `take` or `sim_take` answers that it
still waits, that is not an error: call it again with `job: <number>` to keep waiting (under the agent policy,
booting a shut-down simulator for `sim_take` beyond `slots` waits for an admit too, which you may give your own wait). If xq is missing or does not
work, tell the user instead of going around it.
