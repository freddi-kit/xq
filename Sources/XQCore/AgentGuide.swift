/// How a coding agent (or a person) works through xq: printed by `xq guide`, returned by the MCP tool guide, and
/// pointed to by the Claude Code plugin's skill. It lives here so it always matches the installed xq, and so every
/// agent gets the same text whatever tool it runs in
public enum AgentGuide {
    public static let text = """
        # Working through xq

        Many projects and agents share this Mac's CPU, memory and simulators. xq puts heavy work in one first-come, \
        first-served queue and lends each simulator to one job at a time. Work that skips xq slows down or breaks \
        everyone else's, so go through it every time. The `xq` command and the MCP tools of `xq mcp` (status, take, \
        give, explain, sim_take and the rest) do the same things; use whichever you have.

        ## Commands: xq run

        Run xcodebuild (build, test, archive) and test scripts through `xq run`:

            xq run --label "MyApp tests" -- \\
              xcodebuild -scheme MyApp -destination "platform=iOS Simulator,name=iPhone 17e" test
            xq run --label "MyApp UI tests" --sim "iPhone 17e" -- Tools/uitest.sh "iPhone 17e"

        - Give a label that says which project and what ("<project> <what>"). Others see it.
        - A job borrows the simulators it uses, so no one else uses them at the same time. For xcodebuild, xq reads \
        them from -destination (id= or name=). For anything else (a script, fastlane), or tests without \
        -destination, xq cannot tell: it prints a line with `note simUnknown:` and borrows none, and status shows \
        it in the job's `notes`. Then give them with `--sim "<name or UDID>"` (repeat for more), or `--sim all` \
        for a job that may use any simulator. The command gets the UDIDs in XQ_SIM_UDID and XQ_SIM_UDIDS.
        - xq waits for the turn by itself. Do not poll with pgrep or sleep; to wait for other work, use `xq wait`.
        - Under the agent policy, a job beyond `slots` waits until an agent admits it, and that agent may be you: \
        run `xq run` in the background (not in a call that blocks you), so that you can wait for admits and admit \
        it (see "Under the agent policy" below).

        ## Xcode, and Xcode's MCP tools: take, then give

        Xcode builds, tests and runs apps inside Xcode.app, so xq cannot see that work. Hold a turn around it:

        1. status, to see the queue and the simulators.
        2. take, with a label of your own and the simulators you will use. Keep the job number it returns: several \
        agents (subagents, for example) may share one xq MCP server, so your turn is known by its number. If the \
        answer says the turn waits, your place is kept: call take again with `job: <number>` to keep waiting.
        3. Point Xcode at the simulator you took (its run destination), so it does not use one lent to someone else.
        4. Build, test, run and interact. To run commands from a shell inside the turn, set XQ_JOB_ID to its number: \
        `XQ_JOB_ID=12 xq run --label "MyApp build" -- xcodebuild ...` starts at once, so several commands in a row \
        need only one turn. A plain `xq run` waits in the queue like any other job, behind your own turn.
        5. give with `job: <number>`, as soon as the work is done: also when it failed, and when you stop to wait for \
        a person. Take again later.

        Without the MCP tools, from a shell: `xq take --label "MyApp in Xcode" --sim "iPhone 17e" --owner <pid>`, \
        then `xq give <number>` when done. The turn lasts while the owner runs, and every `xq run` under the owner \
        is inside it, so pass a process that lives as long as the work and runs nobody else's: your shell in a \
        terminal (the default), or `$$` in a script. With the default owner, a shell that ends at once gives the \
        turn back at once, so an agent whose commands each run in a new shell uses the MCP tools instead.

        A turn also ends when its owner exits, or after its minutes (default 60), so a forgotten turn does not hold \
        the queue forever. Do not rely on that.

        ## Simulators by hand

        To use a simulator without building (screenshots, recordings, interacting with an app already installed), \
        borrow it with sim_take and return it with sim_give, the same way as take and give: each simulator has its \
        own line, apart from the build queue. If someone else has it or came first, sim_take waits up to `wait` \
        seconds (default 60) and then gives your number and your place: the place is kept, so call sim_take again \
        with `job: <number>` to keep waiting, and sim_give with `job: <number>` when done (or to stop waiting). The \
        simulator is yours until then, until your agent exits, or after its minutes. From a shell: \
        `xq sim take "<name>" --label "<what>"` waits in the same line (`--no-wait` fails instead) and prints the \
        UDID and its number; `xq sim give <number>` returns it. Only the one who borrowed a simulator gives it back. \
        Never use a simulator that xq says is lent to someone else. Booting a shut-down simulator takes room, so \
        beyond the slots the policy decides it as for one more job: under the agent policy, sim_take then answers \
        that booting it waits for an agent to admit it, and you may admit your own wait (admit with its number; \
        see "Under the agent policy" below). At most maxBootedSimulators may be booted at once (see \
        sim_limit); under the agent policy you may change it with sim_limit, but only when asked or when the Mac \
        is clearly short of memory, since it applies to everyone.

        ## Reading status

        Count pieces of work, not numbers. `Running: 3` is three builds or tests. A simulator loan and the job \
        that uses it are one piece of work with two numbers: the job's line says `iPhone 17e (uses loan #470)`, the \
        simulator's line says `lent to #470 ..., used by #472 ...`, and the loan is not counted again (in the \
        status tool's JSON: the job's `loans`, the lease's `usedBy`, and `counts`). `Waiting: 2 (1 job, 1 \
        simulator)` is everything that waits: the jobs in queue order, then the waits to borrow a simulator \
        (`simulatorWaits` in the JSON), each with why it waits.

        To read status in a script, use `xq status --json` (the status tool returns the same object as structured \
        content): its field names are stable, and `schema` says which shape it is. Do not cut fields out of the text, \
        whose wording may change.

        ## Under the agent policy: admits

        Under the agent policy, a job or a turn beyond `slots`, and the boot of a shut-down simulator for a loan, \
        waits until someone admits it, and that may be you. xq does not judge when: it tells you what waits for an \
        admit and what changed, and you decide. The loop:

        1. Start the work: `xq run` through your tool's way of running a command in the background (one that keeps your \
        shell as its parent), take, or sim_take. Not with `&` or `nohup` in a shell that exits at once: xq tells \
        whose a job is by the processes above it, and then it can only say "owner unknown".
        2. Call wait_for_admit (from a shell: `xq wait --admit`). It returns when something of yours starts or stops \
        waiting for an admit, when something ends while it waits (a job or turn, or a simulator given back), when \
        something of yours starts, ends or leaves the queue (also when someone else admitted it, from the menu say), or \
        after `wait` seconds (up to 600; a long call is fine). It lists what waits for an admit (number, label, how long), what \
        else of yours waits and why, and what changed.
        3. Read explain (`job: <number>`) and status for the figures: the machine, what runs, what the built-in \
        rule alone would say.
        4. Decide: admit it, hold it with a reason, or leave it for now.
        5. Call wait_for_admit again with the `cursor` from its last answer (`xq wait --admit --cursor ...`), so that \
        the same picture is not answered again. Stop when nothing of yours waits.

        When your decision is the same every time ("when at least 10 GB is free, memory pressure is normal and the \
        Mac is not hot, admit it, up to four at once"), write it down as a rule instead of watching for it, in \
        `policyOptions.autoAdmit` of the config:

            "policyOptions": { "autoAdmit": [
              { "label": "MyApp UI test", "minAvailableGB": 10, "maxMemoryPressure": "normal",
                "maxThermal": "fair", "maxRunning": 4, "minSecondsSinceStart": 60 } ] }

        A rule may also have `name`, `project`, and `kind` (`job`, `turn` or `boot`); a condition left out is not \
        checked, and a rule with an unknown key never matches. xq has no rules of its own: it admits only what a \
        rule matches, records it as `admitted (rule: <name>): <figures>`, and wait_for_admit reports it as a \
        change (`#31 MyApp UI test started (admitted (rule: MyApp UI test): ...)`). Whatever no rule matches waits \
        for an admit as before, and explain says which rule matches a job or why none does. A rule in your user \
        config (`xq config path`) applies to every matching job on this Mac, so give it a label only your work \
        uses; one in a project's `.xq/config.json` applies to jobs started in that project. Write rules only when \
        the person you work for agrees, as for any setting.

        status (and `xq status`) also starts with the line `Waiting for an admit: ...` (`waitingForAdmit` in \
        its JSON). That line, like the rest of status, covers everyone's items, so status has no `all`; only the \
        wait tells yours from others'. Yours are the jobs, turns, \
        loans and simulator waits started under your agent's process; subagents that share it are not told apart. \
        `all: true` (`--all`) covers everyone's: admit other people's items only when the person you work for asks.

        ## Rules

        - Change only your own jobs. admit, hold, release, front and cancel act on everyone's queue; use them on \
        other jobs only when the person you work for asks.
        - Under the agent policy, a job beyond the slots (your take too) waits until someone admits it, or a rule \
        someone wrote in `policyOptions.autoAdmit` matches it. You judge, from explain and status; xq only tells you \
        what waits and what changed (wait_for_admit).
        - status answers within a few seconds, however busy the Mac is. What it could not learn in time is named in \
        `late` (and in the text: `CPU unknown (took too long)`, `ps took too long`, simulators `as of` some time \
        ago). Do not admit on such a status: explain waits for real answers.
        - policy_use and config_use change the settings for everyone, and so does a rule in the user config: only \
        when asked.
        - If xq is missing or does not work, say so. Do not run xcodebuild or use simulators without it.
        """
}
