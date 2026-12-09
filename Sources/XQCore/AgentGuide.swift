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

            xq run --label "MyApp tests" --sim "iPhone 17e" -- \\
              xcodebuild -scheme MyApp -destination "id=$XQ_SIM_UDID" test
            xq run --label "MyApp UI tests" -- Tools/uitest.sh "iPhone 17e"

        - Give a label that says which project and what ("<project> <what>"). Others see it.
        - `--sim` borrows a simulator for the job (booted first); the command gets the UDIDs in XQ_SIM_UDID and \
        XQ_SIM_UDIDS. Repeat it for more.
        - xq waits for the turn by itself. Do not poll with pgrep or sleep; to wait for other work, use `xq wait`.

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
        borrow it with sim_take (`xq sim take "<name>" --label "<what>"`) and return it with sim_give \
        (`xq sim give "<name>"`). If someone else has it, sim_take waits up to `wait` seconds (default 60) and then \
        says who has it: call it again to keep waiting (from a shell, `xq sim take --wait` waits until it is free). \
        Never use a simulator that xq says is lent to someone else.

        ## Rules

        - Change only your own jobs. admit, hold, release, front and cancel act on everyone's queue; use them on \
        other jobs only when the person you work for asks.
        - Under the agent policy, a job beyond the slots (your take too) waits until someone admits it. Look with \
        explain first, then admit it if the Mac has room.
        - policy_use and config_use change the settings for everyone: only when asked.
        - If xq is missing or does not work, say so. Do not run xcodebuild or use simulators without it.
        """
}
