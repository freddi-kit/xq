import Foundation
import Testing
@testable import XQCore

/// xq take and xq give, run as a person runs them in a scratch home with fake simulators
@Suite(.serialized) struct CLITakeTests {
    typealias F = QueueFixture

    @Test func takeRefusesBadOptions() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let minutes = try cli.run(["take", "--minutes", "0"])
        #expect(minutes.status == 64)
        #expect(minutes.err.contains("--minutes must be more than 0"))

        let owner = try cli.run(["take", "--owner", "1"])
        #expect(owner.status == 64)
        #expect(owner.err.contains("--owner must be a process id"))

        let dead = try F.deadPid()
        let gone = try cli.run(["take", "--owner", "\(dead)"])
        #expect(gone.status == 1)
        #expect(gone.err == "[xq] no process \(dead) to keep the turn for\n")

        let sim = try cli.run(["take", "--sim", "iPhone 99", "--no-wait"])
        #expect(sim.status == 2)
        #expect(sim.err.hasPrefix("[xq] ") && sim.err.hasSuffix(" (see xq sim list)\n"))
        #expect(F.state(cli).jobs.isEmpty)
    }

    /// The turn belongs to the owner: xq take prints its number and exits, and the turn stays
    @Test func takeAndGiveBackForAnotherOwner() throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "leaseMinutes": 30}"#)
        defer { cli.remove() }
        let owner = try F.Stranger()
        defer { owner.stop() }

        let take = try cli.run(["take", "--owner", "\(owner.pid)", "--label", "MyApp in Xcode", "--no-wait"])
        #expect(take.status == 0, "\(take.err)")
        #expect(take.out == "1\n")
        #expect(take.err == "[xq] #1 MyApp in Xcode: took the turn for 30 min. Give it back with: xq give 1\n")
        let job = try #require(F.state(cli).jobs.first)
        #expect(job.isTake && job.phase == .running && job.wrapperPid == owner.pid)
        let left = try #require(job.until).timeIntervalSinceNow
        #expect(left > 29 * 60 && left <= 30 * 60)

        let status = try cli.run(["status"])
        #expect(status.out.contains("#1 MyApp in Xcode ("))
        #expect(status.out.contains("owner pid \(owner.pid)"))
        #expect(status.out.contains("      a turn taken without a command (give it back with xq give 1), ends in "))

        // Not this shell's: --force is needed
        let refused = try cli.run(["give", "1"])
        #expect(refused.status == 1)
        #expect(refused.err == "[xq] #1 MyApp in Xcode is someone else's turn (pid \(owner.pid)), not one held by this shell "
                + "(use --force to give it back anyway)\n")
        let none = try cli.run(["give"])
        #expect(none.status == 1)
        #expect(none.err == "[xq] no turn is held by this shell; give the job number of one of: #1 MyApp in Xcode\n")

        let give = try cli.run(["give", "#1", "--force"])
        #expect(give.status == 0)
        #expect(give.err == "[xq] gave back #1 MyApp in Xcode\n")
        #expect(F.state(cli).jobs.isEmpty)
        #expect(F.state(cli).history.last.map { $0.id == 1 && $0.status == 0 } == true)

        let again = try cli.run(["give", "1", "--force"])
        #expect(again.status == 1)
        #expect(again.err == "[xq] #1 MyApp in Xcode has already ended: succeeded (see xq history)\n")
        let nothing = try cli.run(["give"])
        #expect(nothing.status == 1)
        #expect(nothing.err == "[xq] no turn is held by this shell\n")
    }

    /// The default owner is the process that ran xq take (here, the test): it holds one turn, and gives it back
    /// without a number
    @Test func takeForThisShell() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let app = try F.folder(cli, "MyApp")
        let take = try cli.run(["take", "--minutes", "5"], cwd: app)
        #expect(take.status == 0, "\(take.err)")
        #expect(take.out == "1\n")
        #expect(take.err == "[xq] #1 by hand in MyApp: took the turn for 5 min. Give it back with: xq give 1\n")
        #expect(F.state(cli).jobs.first?.wrapperPid == getpid())

        let twice = try cli.run(["take", "--label", "MyApp again"])
        #expect(twice.status == 0)
        #expect(twice.out == "1\n")
        #expect(twice.err == "[xq] #1 by hand in MyApp already holds a turn for pid \(getpid()). Give it back with: xq give 1\n")
        #expect(F.state(cli).jobs.count == 1)

        let give = try cli.run(["give"])
        #expect(give.status == 0)
        #expect(give.err == "[xq] gave back #1 by hand in MyApp\n")
        #expect(F.state(cli).jobs.isEmpty)

        // By number, a turn of this shell needs no --force
        #expect(try cli.run(["take", "--label", "Widgets"]).out == "2\n")
        let byNumber = try cli.run(["give", "2"])
        #expect(byNumber.status == 0)
        #expect(byNumber.err == "[xq] gave back #2 Widgets\n")
    }

    @Test func takeWithSimulators() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let owner = try F.Sleeper()
        defer { owner.stop() }
        let iPhone = F.iPhone

        let take = try cli.run(["take", "--owner", "\(owner.pid)", "--label", "MyApp", "--sim", "iPhone 17e"])
        #expect(take.status == 0, "\(take.err)")
        #expect(take.err == "[xq] #1 MyApp: took the turn for 60 min, with iPhone 17e \(iPhone). Give it back with: xq give 1\n")
        #expect(cli.booted(iPhone), "the simulator is booted")
        #expect(F.state(cli).leases.map(\.udid) == [iPhone])

        let give = try cli.run(["give", "1", "--force"])
        #expect(give.err == "[xq] gave back #1 MyApp and its simulators\n")
        #expect(F.state(cli).leases.isEmpty)

        let older = CLI.fakeSims[1].udid
        let noBoot = try cli.run(["take", "--owner", "\(owner.pid)", "--label", "Widgets", "--sim", String(older.prefix(8)), "--no-boot"])
        #expect(noBoot.status == 0, "\(noBoot.err)")
        #expect(noBoot.err.contains(", with iPhone 17e \(older)."))
        #expect(!cli.booted(older))
        #expect(try cli.run(["give", "2", "--force"]).status == 0)

        let all = try cli.run(["take", "--owner", "\(owner.pid)", "--label", "Sketchbook", "--sim", "all"])
        #expect(all.status == 0, "\(all.err)")
        for s in CLI.fakeSims { #expect(all.err.contains("\(s.name) \(s.udid)")) }
        #expect(!cli.booted(older), "all boots none")
        #expect(Set(F.state(cli).leases.map(\.udid)) == Set(CLI.fakeSims.map(\.udid)))
    }

    /// A simulator already lent to this shell is used as it is, not borrowed again
    @Test func takeUsesASimulatorThisShellHolds() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let owner = try F.Sleeper()
        defer { owner.stop() }
        try F.update(cli) { s in
            s.leases = [Lease(udid: F.iPhone, name: "iPhone 17e", label: "Sketchbook", ownerPid: getpid(), id: 1, taker: getpid())]
            s.nextId = 2
        }
        let take = try cli.run(["take", "--owner", "\(owner.pid)", "--label", "MyApp", "--sim", "iPhone 17e"])
        #expect(take.status == 0, "\(take.err)")
        #expect(take.err == "[xq] #2 MyApp: note simHeld: iPhone 17e is already yours (lent to #1 Sketchbook), so the turn uses it as it is\n"
                + "[xq] #2 MyApp: took the turn for 60 min. Give it back with: xq give 2\n")
        #expect(F.state(cli).jobs.first?.sims == [])
    }

    @Test func takeWithoutWaitingFailsWhenTheQueueIsFull() throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let job = try F.job(cli, "MyApp")
        defer { F.stop(job) }
        try F.until(cli, 1, is: .running)
        let owner = try F.Sleeper()
        defer { owner.stop() }

        let r = try cli.run(["take", "--owner", "\(owner.pid)", "--label", "Widgets", "--no-wait"])
        #expect(r.status == 1)
        #expect(r.out.isEmpty)
        #expect(r.err == "[xq] the turn cannot start now: waiting for an agent to admit it (xq admit 2, or the MCP tool admit)\n")
        #expect(F.state(cli).jobs.map(\.id) == [1])
        #expect(F.state(cli).history.last.map { $0.id == 2 && $0.status == nil } == true)
    }

    /// Inside a job, a turn has already come
    @Test func takeRefusesInsideAJob() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let job = try F.job(cli, "MyApp")
        defer { F.stop(job) }
        try F.until(cli, 1, is: .running)
        let owner = try F.Sleeper()
        defer { owner.stop() }
        let r = try cli.run(["take", "--owner", "\(owner.pid)"], env: ["XQ_JOB_ID": "1"])
        #expect(r.status == 1)
        #expect(r.err == "[xq] inside #1 MyApp, which already has a turn: run the work here without xq take "
                + "(a new turn would wait for that one)\n")
        #expect(F.state(cli).jobs.count == 1)
    }

    /// A take that waits starts once it is admitted
    @Test func takeWaitsForItsTurn() throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let job = try F.job(cli, "MyApp")
        defer { F.stop(job) }
        try F.until(cli, 1, is: .running)
        let owner = try F.Sleeper()
        defer { owner.stop() }

        let take = F.Pending(cli, ["take", "--owner", "\(owner.pid)", "--label", "Widgets"])
        try F.until(cli, 2, is: .waiting)
        #expect(try cli.run(["admit", "2"]).status == 0)
        let r = try take.finish()
        #expect(r.status == 0, "\(r.err)")
        #expect(r.out == "2\n")
        #expect(r.err.hasPrefix("[xq] #2 Widgets: took the turn for 60 min"))
        #expect(r.err.hasSuffix(". Give it back with: xq give 2\n"))
        #expect(F.state(cli).jobs.first { $0.id == 2 }?.wrapperPid == owner.pid)
    }

    /// A take that waits is withdrawn by a signal, or given back from the shell that started it
    @Test func aWaitingTakeIsWithdrawnOrGivenBack() throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let job = try F.job(cli, "MyApp")
        defer { F.stop(job) }
        try F.until(cli, 1, is: .running)
        let owner = try F.Sleeper()
        defer { owner.stop() }

        let signalled = try cli.start(["take", "--owner", "\(owner.pid)", "--label", "Widgets"])
        defer { F.stop(signalled) }
        try F.until(cli, 2, is: .waiting)
        signalled.terminate()
        signalled.waitUntilExit()
        #expect(signalled.terminationStatus == 128 + SIGTERM)
        #expect(F.state(cli).jobs.map(\.id) == [1])
        #expect(F.state(cli).history.last.map { $0.id == 2 && $0.status == nil } == true)

        // Its waiter is this shell's child, so no --force is needed
        let given = F.Pending(cli, ["take", "--owner", "\(owner.pid)", "--label", "Sketchbook"])
        try F.until(cli, 3, is: .waiting)
        let give = try cli.run(["give", "3"])
        #expect(give.status == 0)
        #expect(give.err == "[xq] gave back #3 Sketchbook\n")
        let r = try given.finish()
        #expect(r.status == 130)
        #expect(r.err.hasSuffix("[xq] #3 was withdrawn\n"))
    }

    @Test func giveRefusals() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let missing = try cli.run(["give", "99"])
        #expect(missing.status == 1)
        #expect(missing.err == "[xq] #99 is not in the queue (see xq status)\n")

        // A job with a command ends with its command
        let job = try F.job(cli, "MyApp")
        defer { F.stop(job) }
        try F.until(cli, 1, is: .running)
        let command = try cli.run(["give", "1"])
        #expect(command.status == 1)
        #expect(command.err == "[xq] #1 runs a command, so it ends with its command (to stop it: xq cancel 1)\n")

        // An agent's turn
        let agent = try F.Stranger()
        defer { agent.stop() }
        try F.update(cli) { s in
            s.jobs.append(F.take(2, "agent work", owner: agent.pid, agent: true))
            s.nextId = 3
        }
        let refused = try cli.run(["give", "2"])
        #expect(refused.status == 1)
        #expect(refused.err == "[xq] #2 agent work is an agent's turn (pid \(agent.pid)), not one held by this shell "
                + "(use --force to give it back anyway)\n")

        // A turn whose owner is gone may be given back by anyone
        let dead = try F.deadPid()
        try F.update(cli) { s in
            s.jobs.append(F.take(3, "MyApp in Xcode", owner: dead))
            s.nextId = 4
        }
        let orphan = try cli.run(["give", "3"])
        #expect(orphan.status == 0)
        #expect(orphan.err == "[xq] gave back #3 MyApp in Xcode\n")
    }

    /// The state cannot be written: the take is refused before it waits
    @Test func takeFailsWhenTheStateCannotBeWritten() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let owner = try F.Sleeper()
        defer { owner.stop() }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: cli.home.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.home.path) }
        let r = try cli.run(["take", "--owner", "\(owner.pid)", "--label", "MyApp"])
        #expect(r.status == 2)
        #expect(r.err.hasPrefix("[xq] cannot write the state: "))
    }
}
