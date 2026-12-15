import Foundation
import Testing
@testable import XQCore

/// xq wait --admit, and the reminders of a waiting xq run and xq sim take, run as an agent's harness or a person runs
/// them (the agent policy, slots 1)
@Suite(.serialized) struct CLIAdmitTests {
    typealias F = QueueFixture

    /// `xq run --label <label> -- sleep 300` in its own folder (long enough for a slow Mac; stopped by the test)
    func job(_ cli: CLI, _ label: String, env: [String: String] = [:]) async throws -> Background {
        try await cli.background(["run", "--label", label, "--", "sleep", "300"], env: env, cwd: F.folder(cli, label))
    }

    /// The cursor that xq wait --admit printed on standard error
    func cursor(_ err: String) throws -> String {
        let r = try #require(err.range(of: #"--cursor "[0-9A-Fa-frw.;,-]+""#, options: .regularExpression))
        return String(err[r].dropFirst("--cursor \"".count).dropLast())
    }

    @Test func optionsGoWithAdmit() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        for args in [["wait", "--admit", "3"], ["wait", "--all"], ["wait", "--follow"], ["wait", "--admit", "--cursor", "soon"],
                     ["wait", "--admit", "--owner", "1"], ["wait", "--admit", "--all", "--owner", "5"], ["wait", "--admit", "--timeout", "-1"]] {
            let r = try await cli.run(args)
            #expect(r.status != 0, "\(args)")
        }
        let gone = try await cli.run(["wait", "--admit", "--owner", "\(try await F.deadPid())"])
        #expect(gone.status == 1 && gone.err.hasPrefix("[xq] no process "))
        // Under another policy, nothing waits for an admit: it says so at once
        let cores = try await cli.run(["wait", "--admit"])
        #expect(cores.status == 0 && cores.out.isEmpty)
        #expect(cores.err == "[xq] The policy is cores, not agent: nothing waits for an admit under it (the policy decides when jobs start).\n")
        let follow = try await cli.run(["wait", "--admit", "--follow", "--timeout", "1"])
        #expect(follow.status == 0 && follow.err.components(separatedBy: "The policy is cores").count == 2)
    }

    /// (a) a job starts waiting for an admit, (c) the same picture with the cursor waits, (b) a running job ends while
    /// another waits, (e) another owner's job is left out unless asked for all, and --follow
    @Test func waitsForAdmitsAndChanges() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        // #1 runs until the test creates this file (a signal would wait for ps, which is slow on a busy Mac)
        let done = cli.home.appendingPathComponent("done")
        let first = try await cli.background(["run", "--label", "Widgets", "--", "/bin/sh", "-c",
                                              "while [ ! -e '\(done.path)' ]; do sleep 0.2; done"], cwd: F.folder(cli, "Widgets"))
        defer { first.stop() }
        try await F.until(cli, 1, is: .running)
        let waiting = try await cli.background(["wait", "--admit", "--timeout", "30"])
        defer { waiting.stop() }
        let second = try await job(cli, "MyApp", env: ["XQ_REMINDER_SECONDS": "1"])
        defer { second.stop() }
        #expect(await waiting.finish(seconds: 40) == 0)
        #expect(waiting.out.hasPrefix("waits for an admit: #2 MyApp ("), "\(waiting.out)\(waiting.err)")
        #expect(waiting.err.hasPrefix("[xq] Something new waits for an admit.\n"))
        let c = try cursor(waiting.err)
        #expect(c.contains(";2;"))

        // The same picture again: nothing until the deadline
        let same = try await cli.run(["wait", "--admit", "--cursor", c, "--timeout", "2"])
        #expect(same.status == 0)
        #expect(same.out.hasPrefix("waits for an admit: #2 MyApp ("))
        #expect(same.err.hasPrefix("[xq] Nothing changed before the deadline.\n"))

        // The waiting xq run says it again every few minutes (every second here)
        try await cli.eventually("the reminder") { second.err.contains("#2 MyApp: still waits for an admit (for ") }
        #expect(second.err.contains(": xq admit 2, or the MCP tool admit\n"))

        // #2 is admitted and runs; #3 waits for an admit
        #expect(try await cli.run(["admit", "2"]).status == 0)
        try await F.until(cli, 2, is: .running)
        let third = try await job(cli, "Sketchbook")
        defer { third.stop() }
        try await F.until(cli, 3, is: .waiting)
        let now = try await cli.run(["wait", "--admit", "--timeout", "20"])
        #expect(now.out.contains("waits for an admit: #3 Sketchbook ("), "\(now.out)\(now.err)")
        let c3 = try cursor(now.err)
        let pending = try await cli.background(["wait", "--admit", "--cursor", c3, "--timeout", "60"])
        defer { pending.stop() }
        try Data().write(to: done)
        #expect(await pending.finish(seconds: 90) == 0)
        #expect(pending.out.contains("waits for an admit: #3 Sketchbook ("), "\(pending.out)\(pending.err)")
        #expect(pending.out.contains("changed: #1 Widgets (Widgets) ended: succeeded after "))
        // #1 is the caller's own job
        #expect(pending.err.hasPrefix("[xq] Something of yours started, ended or left.\n"))

        // Another owner's: only with --all
        let owner = try await F.Sleeper()
        defer { owner.stop() }
        let theirs = try await cli.run(["wait", "--admit", "--owner", "\(owner.pid)", "--timeout", "1"])
        #expect(theirs.status == 0 && theirs.out.isEmpty, "\(theirs.out)")
        #expect(theirs.err.contains("--owner \(owner.pid) --cursor"))
        let all = try await cli.run(["wait", "--admit", "--all", "--timeout", "20"])
        #expect(all.out.contains("waits for an admit: #3 Sketchbook ("), "\(all.out)\(all.err)")
        #expect(all.err.contains("xq wait --admit --all --cursor"))

        // --follow prints an item that still waits once
        let follow = try await cli.run(["wait", "--admit", "--follow", "--timeout", "3"])
        #expect(follow.status == 0)
        #expect(follow.out.components(separatedBy: "waits for an admit: #3").count == 2, "\(follow.out)")
    }

    /// (d) booting a simulator for a loan waits for an admit, and the boot is reported
    @Test func aBootForALoanWaitsForAnAdmit() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let first = try await job(cli, "Widgets")
        defer { first.stop() }
        try await F.until(cli, 1, is: .running)
        let take = try await cli.background(["sim", "take", "iPhone 17e", "--label", "Sketchbook shots"],
                                            env: ["XQ_REMINDER_SECONDS": "1"])
        defer { take.stop() }
        let r = try await cli.run(["wait", "--admit", "--timeout", "20"])
        #expect(r.out.contains("waits for an admit: #2 iPhone 17e boot for Sketchbook shots ("), "\(r.out)\(r.err)")
        try await cli.eventually("the reminder") { take.err.contains("#2 Sketchbook shots: still waits for an admit (for ") }
        let status = try await cli.run(["status"])
        #expect(status.out.hasPrefix("Waiting for an admit: #2 iPhone 17e boot for Sketchbook shots ("))
    }

    /// A rule in policyOptions.autoAdmit lets a job in beyond slots: xq run says so, and the history names the rule.
    /// A job no rule matches still waits for an admit
    @Test func aRuleAdmitsWhatItMatches() async throws {
        let cli = try CLI(config: #"""
            {"watch": ["no-such-process"], "policy": "agent", "slots": 1, "rampSeconds": 0,
             "policyOptions": {"autoAdmit": [{"name": "UI tests", "label": "MyApp UI", "maxRunning": 2}]}}
            """#)
        defer { cli.remove() }
        let first = try await job(cli, "Widgets")
        defer { first.stop() }
        try await F.until(cli, 1, is: .running)
        let other = try await job(cli, "Sketchbook")
        defer { other.stop() }
        try await F.until(cli, 2, is: .waiting)
        let waits = try await cli.run(["wait", "--admit", "--timeout", "20"])
        #expect(waits.out.contains("waits for an admit: #2 Sketchbook ("), "\(waits.out)\(waits.err)")
        // Behind #2 in the queue, so #2 goes first: it is withdrawn
        other.stop()
        try await cli.eventually("#2 has left") { !F.state(cli).jobs.contains { $0.id == 2 } }
        let r = try await cli.run(["run", "--label", "MyApp UI tests", "--", "true"], cwd: F.folder(cli, "MyApp"))
        #expect(r.status == 0, "\(r.err)")
        #expect(r.err.contains("#3 MyApp UI tests: admitted (rule: UI tests): 1 running\n"), "\(r.err)")
        let history = try await cli.run(["history"])
        #expect(history.out.contains("policy agent (rule: UI tests)"), "\(history.out)")
    }

    /// An xq run whose shell exited is handed to launchd: whose it is cannot be told, so it is listed apart
    @Test func aJobWhoseShellExitedIsListedApart() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let first = try await job(cli, "Widgets")
        defer { first.stop() }
        try await F.until(cli, 1, is: .running)
        let sh = try await cli.shell(#""$XQ" run --label orphan -- sleep 300 </dev/null >/dev/null 2>&1 &"#)
        #expect(sh.status == 0)
        try await F.until(cli, 2, is: .waiting)
        let orphan = try #require(F.state(cli).jobs.first { $0.id == 2 }?.wrapperPid)
        defer { kill(orphan, SIGTERM) }
        try await cli.eventually("launchd takes it") { ProcTable.parentPid(of: orphan) == 1 }
        let r = try await cli.run(["wait", "--admit", "--timeout", "20"])
        #expect(r.out.hasPrefix("waits for an admit, owner unknown (its shell has exited): #2 orphan ("), "\(r.out)\(r.err)")
    }
}
