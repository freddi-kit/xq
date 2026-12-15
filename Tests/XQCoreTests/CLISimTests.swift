import Foundation
import Testing
@testable import XQCore

/// xq sim: list, take, give, idle and tidy, run as a person or a script runs them (fake simulators, scratch home)
@Suite(.serialized) struct CLISimTests {
    static let phone = "AAAA1111-0000-0000-0000-000000000001"
    static let oldPhone = "AAAA2222-0000-0000-0000-000000000002"
    static let pad = "BBBB1111-0000-0000-0000-000000000003"

    @Test func listShowsEachSimulatorWithWhatHoldsIt() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "neverUse": ["\#(Self.oldPhone)"], "keepBooted": ["\#(Self.pad)"]}"#)
        defer { cli.remove() }
        // xq sim alone lists them
        let list = try await cli.run(["sim"])
        #expect(list.status == 0)
        #expect(list.out.contains("iPhone 17e (iOS 27.0) AAAA1111  shut down, free"))
        #expect(list.out.contains("iPhone 17e (iOS 26.2) AAAA2222  shut down, never lent"))
        #expect(list.out.contains("iPad Pro 11-inch (M5) (iOS 27.0) BBBB1111  booted, kept booted, free"))

        let id = try await cli.lendElsewhere("AAAA1111", label: "MyApp")
        let waiter = try await cli.background(["sim", "take", "AAAA1111", "--label", "Widgets"])
        defer { waiter.stop() }
        try await cli.eventually("the wait is listed") { try await cli.run(["sim", "list"]).out.contains("waiting: #") }
        let line = try #require(try await cli.run(["sim", "list"]).out.split(separator: "\n").first { $0.contains("AAAA1111") })
        #expect(line.contains("lent to #\(id) MyApp (ends in"))
        #expect(line.contains("waiting: #\(id + 1) Widgets"))
    }

    /// Started in a folder that was deleted (a test that timed out and cleaned up before its child read the folder),
    /// xq used to climb "..", "../.." forever looking for a project's .xq, at full CPU
    @Test func runsInADeletedFolder() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let gone = try cli.folder("Gone")
        // exec: if it hangs, stopping the shell stops xq too (a child of the shell would be left running)
        let take = try await cli.launch("/bin/sh", ["-c", #"""
            cd "$GONE" && rmdir "$GONE" || exit 9
            exec "$XQ" sim take AAAA2222 --label "Sketchbook shots" --no-boot --no-wait
            """#], env: ["GONE": gone.path])
        defer { take.stop() }
        #expect(await take.finish(seconds: 30) == 0, "\(take.err)")
        #expect(take.err.contains("Sketchbook shots: borrowed iPhone 17e (iOS 26.2)"), "\(take.err)")
    }

    @Test func takePrintsTheUDIDAndGiveReturnsItByNumber() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        // The first characters of a UDID; the label says where it was taken; --no-boot leaves it shut down
        let take = try await cli.run(["sim", "take", "AAAA2222", "--no-boot", "--no-wait"], cwd: try cli.folder("Sketchbook"))
        #expect(take.status == 0, "\(take.err)")
        #expect(take.out == Self.oldPhone + "\n")
        #expect(take.err.contains("by hand in Sketchbook: borrowed iPhone 17e (iOS 26.2) for 60 min. Return it with: xq sim give"))
        #expect(!take.err.contains("booting"))
        #expect(!cli.booted(Self.oldPhone))
        let id = try #require(CLI.loanNumber(take.err))

        // --minutes sets how long; a shut-down one is booted
        let pad = try await cli.run(["sim", "take", "iPhone 17e", "-l", "Widgets", "--minutes", "5", "--no-wait"])
        #expect(pad.status == 0, "\(pad.err)")
        #expect(pad.err.contains("booting iPhone 17e"))
        #expect(pad.err.contains("Widgets: borrowed iPhone 17e (iOS 27.0) for 5 min"))
        #expect(cli.booted(Self.phone))
        let until = try #require(cli.state().leases.first { $0.udid == Self.phone }?.until)
        #expect(abs(until.timeIntervalSinceNow - 300) < 60)

        let give = try await cli.run(["sim", "give", "\(id)"])
        #expect(give.status == 0, "\(give.err)")
        #expect(give.err.contains("returned iPhone 17e (#\(id) by hand in Sketchbook)"))
        // By name: the one still lent
        let byName = try await cli.run(["sim", "give", "iPhone 17e"])
        #expect(byName.status == 0, "\(byName.err)")
        #expect(byName.err.contains("returned iPhone 17e (#\(id + 1) Widgets)"))
        #expect(cli.state().leases.isEmpty)
    }

    @Test func takeRefusesWhatItCannotLend() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "neverUse": ["\#(Self.pad)"]}"#)
        defer { cli.remove() }
        let unknown = try await cli.run(["sim", "take", "iPhone 1", "--no-wait"])
        #expect(unknown.status == 2)
        #expect(unknown.err.contains("no such simulator: iPhone 1 (see xq sim list)"))

        let minutes = try await cli.run(["sim", "take", "iPhone 17e", "--minutes", "0"])
        #expect(minutes.status == 64)
        #expect(minutes.err.contains("--minutes must be more than 0"))
        let owner = try await cli.run(["sim", "take", "iPhone 17e", "--owner", "1"])
        #expect(owner.status == 64)
        #expect(owner.err.contains("--owner must be a process id"))

        // An owner that has already exited
        let gone = try await QueueFixture.deadPid()
        let dead = try await cli.run(["sim", "take", "iPhone 17e", "--owner", "\(gone)"])
        #expect(dead.status == 1)
        #expect(dead.err.contains("no process \(gone) to keep the simulator for"))

        let never = try await cli.run(["sim", "take", "BBBB1111", "--no-wait"])
        #expect(never.status == 1)
        #expect(never.err.contains("iPad Pro 11-inch (M5) (BBBB1111) is never lent (neverUse in the config)"))

        // Lent to someone else: --no-wait fails at once and leaves no wait behind
        _ = try await cli.lendElsewhere("iPhone 17e", label: "MyApp")
        let busy = try await cli.run(["sim", "take", "iPhone 17e", "-l", "Widgets", "--no-wait"])
        #expect(busy.status == 1)
        #expect(busy.err.contains("iPhone 17e cannot be lent now: lent to #1 MyApp"))
        #expect(cli.state().simWaits.isEmpty)
        #expect(cli.state().withdrawn.contains(2))
        #expect(busy.out.isEmpty)
    }

    @Test func waitsInTheSimulatorsLineUntilItIsGivenBack() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let id = try await cli.lendElsewhere("iPhone 17e", label: "MyApp")
        let second = try await cli.background(["sim", "take", "iPhone 17e", "-l", "Widgets"])
        defer { second.stop() }
        try await cli.eventually("the second waits") { second.err.contains("waiting for iPhone 17e (place 1 of 1): lent to #\(id) MyApp") }
        // From another shell, so that the second's loan (this test's) is not its own
        let third = try await cli.launch("/bin/sh", ["-c", CLI.ownShell(#""$XQ" sim take "iPhone 17e" -l Sketchbook --no-boot"#)])
        defer { third.stop() }
        try await cli.eventually("the third waits behind it") { third.err.contains("waiting for iPhone 17e (place 2 of 2)") }

        #expect(try await cli.run(["sim", "give", "\(id)"]).status == 0)
        #expect(await second.finish() == 0, "\(second.err)")
        #expect(second.out == Self.phone + "\n")
        #expect(second.err.contains("booting iPhone 17e"))
        #expect(second.err.contains("Widgets: borrowed iPhone 17e (iOS 27.0) for 60 min"))
        #expect(cli.booted(Self.phone))
        // The third now waits for the second's loan
        try await cli.eventually("the third waits for the second's loan") { third.err.contains("lent to #\(id + 1) Widgets") }
        #expect(third.isRunning)
        #expect(try await cli.run(["sim", "give", "\(id + 1)"]).status == 0)
        #expect(await third.finish() == 0, "\(third.err)")
        #expect(third.out == Self.phone + "\n")
    }

    @Test func ctrlCGetsOutOfLine() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        _ = try await cli.lendElsewhere("iPhone 17e", label: "MyApp")
        let waiter = try await cli.background(["sim", "take", "iPhone 17e", "-l", "Widgets"])
        defer { waiter.stop() }
        try await cli.eventually("it waits") { waiter.err.contains("waiting for iPhone 17e") }
        waiter.signal(SIGINT)
        #expect(await waiter.finish() == 128 + SIGINT)
        #expect(waiter.err.contains("withdrew #2"))
        #expect(waiter.out.isEmpty)
        #expect(cli.state().simWaits.isEmpty)
        #expect(cli.state().withdrawn.contains(2))
    }

    @Test func giveWithdrawsAWaitByNumber() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        _ = try await cli.lendElsewhere("iPhone 17e", label: "MyApp")
        let waiter = try await cli.background(["sim", "take", "iPhone 17e", "-l", "Widgets"])
        defer { waiter.stop() }
        try await cli.eventually("it waits") { waiter.err.contains("waiting for iPhone 17e") }
        let give = try await cli.run(["sim", "give", "#2"])
        #expect(give.status == 0, "\(give.err)")
        #expect(give.err.contains("withdrew #2 Widgets (waiting for iPhone 17e)"))
        // The waiter is told (SIGTERM), or finds the wait withdrawn
        #expect(await waiter.finish() == 143)
        #expect(waiter.out.isEmpty)
        // The loan stays
        #expect(cli.state().leases.map(\.label) == ["MyApp"])
    }

    /// A loan that has already ended, given back again: exit 0, and when and how it ended. A script that borrows without
    /// --owner is told so; with --owner $$ the loan ends with the script, and giving it back says that
    @Test func giveSaysWhatBecameOfALoanAndScriptsHearOfOwner() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let take = try await cli.run(["sim", "take", "AAAA2222", "--no-boot", "--no-wait", "-l", "shots"])
        #expect(take.status == 0, "\(take.err)")
        #expect(!take.err.contains("noOwner"), "not run by a script")
        let id = try #require(CLI.loanNumber(take.err))
        #expect(try await cli.run(["sim", "give", "\(id)"]).status == 0)
        let again = try await cli.run(["sim", "give", "\(id)"])
        #expect(again.status == 0, "\(again.err)")
        #expect(again.err.contains("#\(id) shots (iPhone 17e) was already returned at "), "\(again.err)")
        #expect(again.err.contains(": given back (xq sim give); nothing to give back"), "\(again.err)")
        let never = try await cli.run(["sim", "give", "#999"])
        #expect(never.status == 1)
        #expect(never.err.contains("#999 is not borrowed or waited for (see xq sim list)"))

        // A shell given its commands with -c (as an agent's command tool) hears nothing
        let agent = try await cli.shell(#""$XQ" sim take AAAA2222 --no-boot --no-wait -l agent"#)
        #expect(agent.status == 0 && !agent.err.contains("noOwner"), "\(agent.err)")
        #expect(try await cli.run(["sim", "give", "AAAA2222", "--force"]).status == 0)

        // A script file without --owner is told; the loan stays after it exits
        let plain = cli.home.appendingPathComponent("shots.sh")
        try Data(CLI.ownShell(#""$XQ" sim take AAAA2222 --no-boot --no-wait -l "MyApp shots""#).utf8).write(to: plain)
        let p = try await cli.launch("/bin/sh", [plain.path])
        #expect(await p.finish() == 0, "\(p.err)")
        #expect(p.err.contains("MyApp shots: note noOwner: borrowed without --owner from the script shots.sh, so the loan stays if the script stops"), "\(p.err)")
        #expect(p.err.contains("xq sim take --owner $$"), "\(p.err)")
        #expect(cli.state().leases.map(\.label) == ["MyApp shots"])
        #expect(try await cli.run(["sim", "give", "AAAA2222", "--force"]).status == 0)

        // With --owner $$: no note, and once the script has exited, giving it back says its owner exited
        let owned = cli.home.appendingPathComponent("owned.sh")
        try Data(CLI.ownShell(#""$XQ" sim take AAAA2222 --no-boot --no-wait -l "MyApp owned" --owner $$"#).utf8).write(to: owned)
        let o = try await cli.launch("/bin/sh", [owned.path])
        #expect(await o.finish() == 0, "\(o.err)")
        #expect(!o.err.contains("noOwner"), "\(o.err)")
        let n = try #require(CLI.loanNumber(o.err))
        let gone = try await cli.run(["sim", "give", "\(n)"])
        #expect(gone.status == 0, "\(gone.err)")
        #expect(gone.err.contains("#\(n) MyApp owned (iPhone 17e) was already returned at "), "\(gone.err)")
        #expect(gone.err.contains(": its owner (pid "), "\(gone.err)")
        #expect(cli.state().leases.isEmpty)
    }

    @Test func giveRefusesWhatIsNotYours() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let none = try await cli.run(["sim", "give", "iPhone 17e"])
        #expect(none.status == 1)
        #expect(none.err.contains("iPhone 17e is not borrowed or waited for (see xq sim list)"))

        // Kept for another process that runs (not this shell, not above it)
        let other = try await QueueFixture.Sleeper()
        defer { other.stop() }
        _ = try await cli.lendElsewhere("AAAA1111", label: "Widgets", owner: other.pid)
        let refused = try await cli.run(["sim", "give", "AAAA1111"])
        #expect(refused.status == 1)
        #expect(refused.err.contains("iPhone 17e is lent to #1 Widgets, not to you (use --force to give it back anyway)"))
        #expect(cli.state().leases.count == 1)

        // A wait of another shell's xq sim take
        let waiter = try await cli.background(["sim", "take", "AAAA1111", "-l", "Sketchbook"])
        defer { waiter.stop() }
        try await cli.eventually("it waits") { waiter.err.contains("waiting for iPhone 17e") }
        let notMine = try await cli.shell(#""$XQ" sim give 2"#)
        #expect(notMine.status == 1)
        #expect(notMine.err.contains("#2 is Sketchbook, waiting for iPhone 17e, not to you (use --force to give it back anyway)"))
        let forcedWait = try await cli.shell(#""$XQ" sim give 2 --force"#)
        #expect(forcedWait.status == 0, "\(forcedWait.err)")
        #expect(forcedWait.err.contains("withdrew #2 Sketchbook"))
        #expect(await waiter.finish() == 143)

        let forced = try await cli.run(["sim", "give", "AAAA1111", "--force"])
        #expect(forced.status == 0, "\(forced.err)")
        #expect(forced.err.contains("returned iPhone 17e (#1 Widgets)"))
        #expect(cli.state().leases.isEmpty)
    }

    @Test func giveRefusesAJobsSimulatorWithoutForce() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let job = try await cli.background(["run", "--sim", "iPhone 17e", "--no-boot", "-l", "MyApp tests", "--", "/bin/sleep", "30"])
        defer { job.stop() }
        try await cli.eventually("the job has it") { cli.state().leases.contains { $0.jobId != nil } }
        let refused = try await cli.run(["sim", "give", "iPhone 17e"])
        #expect(refused.status == 1)
        #expect(refused.err.contains("iPhone 17e is borrowed by the job #1 MyApp tests; it is returned when the job ends (use --force to give it back anyway)"))
        let forced = try await cli.run(["sim", "give", "iPhone 17e", "--force"])
        #expect(forced.status == 0, "\(forced.err)")
        #expect(forced.err.contains("returned iPhone 17e (#1 MyApp tests)"))
        #expect(cli.state().leases.isEmpty)
    }

    @Test func idleShutsDownSimulatorsUnusedForLong() async throws {
        let lone = CLI.lonePad()
        let pad = lone.udid, shown = "iPad Pro 11-inch (M5) (iOS 27.0) \(pad.prefix(8))"
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "idleShutdownMinutes": 1}"#, sims: [lone])
        defer { cli.remove() }
        // Unused from now on: it says how long is left
        let first = try await cli.run(["sim", "idle"])
        #expect(first.status == 0)
        #expect(!first.err.contains("shut down:"))
        #expect(first.out.contains("\(shown)  booted, free, shutdown in"))
        #expect(cli.booted(pad))

        try cli.edit { $0.simIdleSince[pad] = Date().addingTimeInterval(-120) }
        let second = try await cli.run(["sim", "idle"])
        #expect(second.status == 0)
        #expect(second.err.contains("shut down: \(shown)"), "\(second.all)")
        #expect(second.out.isEmpty)
        #expect(!cli.booted(pad))
        // The lease that held it while it shut down is gone
        #expect(cli.state().leases.isEmpty)
    }

    /// A simulator that only a waiting job holds is shut down after the idle time (idleShutdownWhileWaiting), and the
    /// job boots it again before its command starts: one it borrows (--sim), and a loan of its shell it uses as it is
    @Test(arguments: [false, true]) func waitingJobsSimulatorIsShutDownAndBootedAgain(loan: Bool) async throws {
        let lone = CLI.lonePad()
        let pad = lone.udid, shown = "iPad Pro 11-inch (M5) (iOS 27.0) \(pad.prefix(8))"
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "idleShutdownMinutes": 1}"#, sims: [lone])
        defer { cli.remove() }
        let project = try cli.folder("MyApp")
        // The job ahead uses the same DerivedData, so the next one waits for it
        let ahead = try await cli.background(["run", "--label", "build", "--", "sleep", "30"], cwd: project)
        defer { ahead.stop(); ahead.remove() }
        try await cli.eventually("#1 runs", seconds: 60) { cli.state().running.contains { $0.id == 1 } }
        #expect(cli.state().running.count == 1, "\(ahead.err)")
        let script = (loan ? #""$XQ" sim take "$SIM" -l shots --owner $$ --no-wait && "# : "")
            + #""$XQ" run --label tests --sim "$SIM" -- sh -c 'echo ran'"#
        let tests = try await cli.launch("/bin/sh", ["-c", CLI.ownShell(script)], env: ["SIM": pad], cwd: project)
        defer { tests.stop(); tests.remove() }
        try await cli.eventually("the tests wait") { cli.state().waiting.contains { $0.label == "tests" } }
        #expect(cli.state().waiting.first?.loans == (loan ? [pad] : []))

        let first = try await cli.run(["sim", "idle"])
        #expect(first.status == 0)
        #expect(first.out.contains(loan ? "\(shown)  booted, lent to #2 shots" : "\(shown)  booted, free, shutdown in"), "\(first.all)")
        #expect(first.out.contains("while its job waits") == loan, "\(first.out)")
        try cli.edit { $0.simIdleSince[pad] = Date().addingTimeInterval(-120) }
        let second = try await cli.run(["sim", "idle"])
        #expect(second.err.contains("shut down: \(shown)"), "\(second.all)")
        #expect(!cli.booted(pad))
        #expect(cli.state().leases.map(\.label) == (loan ? ["shots"] : []), "the loan stays; the lease held while shutting down is gone")

        // Once the job ahead ends, the job boots it, then runs its command
        ahead.stop()
        let status = await tests.finish(seconds: 30)
        #expect(status == 0, "\(tests.err)")
        #expect(tests.err.contains("booting iPad Pro 11-inch (M5)"), "\(tests.err)")
        #expect(tests.out.contains("ran"))
        #expect(cli.booted(pad))
    }

    @Test func idleLeavesThemAloneWhenTurnedOff() async throws {
        let lone = CLI.lonePad()
        let pad = lone.udid
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "idleShutdownMinutes": 0}"#, sims: [lone])
        defer { cli.remove() }
        try cli.edit { $0.simIdleSince[pad] = Date().addingTimeInterval(-3600) }
        let idle = try await cli.run(["sim", "idle"])
        #expect(idle.status == 0)
        #expect(idle.out == "iPad Pro 11-inch (M5) (iOS 27.0) \(pad.prefix(8))  booted, free\n")
        #expect(cli.booted(pad))
    }

    @Test func tidyListsThenShutsDownWhatNobodyBorrowed() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        #expect(try await cli.run(["sim", "take", "AAAA1111", "-l", "MyApp", "--no-wait"]).status == 0)
        #expect(cli.booted(Self.phone))

        let dry = try await cli.run(["sim", "tidy"])
        #expect(dry.status == 0)
        #expect(dry.err.contains("would shut down: iPad Pro 11-inch (M5) (iOS 27.0) BBBB1111"))
        #expect(!dry.err.contains("AAAA1111"))
        #expect(dry.err.contains("listed only. To shut them down: xq sim tidy --yes"))
        #expect(cli.booted(Self.pad))

        let yes = try await cli.run(["sim", "tidy", "--yes"])
        #expect(yes.status == 0)
        #expect(yes.err.contains("shut down: iPad Pro 11-inch (M5) (iOS 27.0) BBBB1111"))
        #expect(!yes.err.contains("listed only"))
        #expect(!cli.booted(Self.pad))
        #expect(cli.booted(Self.phone))

        let again = try await cli.run(["sim", "tidy", "--yes"])
        #expect(again.err.contains("no simulator to shut down"))
    }

    @Test func tidyKeepsKeepBootedAndWaitsForJobs() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "keepBooted": ["\#(Self.pad)"]}"#)
        defer { cli.remove() }
        let kept = try await cli.run(["sim", "tidy", "--yes"])
        #expect(kept.status == 0)
        #expect(kept.err.contains("no simulator to shut down"))
        #expect(cli.booted(Self.pad))

        let job = try await cli.background(["run", "--no-auto-sim", "--", "/bin/sleep", "30"])
        defer { job.stop() }
        try await cli.eventually("the job runs") { !cli.state().running.isEmpty }
        let busy = try await cli.run(["sim", "tidy", "--yes"])
        #expect(busy.status == 1)
        #expect(busy.err.contains("jobs are running or waiting, so nothing is shut down (see xq status)"))
    }

    @Test func insideAJobItsSimulatorIsUsedAsItIs() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        // In the job's command: its own simulator at once, and another one kept while the job runs
        let script = #"""
            "$XQ" sim take AAAA1111 --no-wait || exit 9
            "$XQ" sim take AAAA2222 --no-boot --no-wait || exit 8
            "$XQ" sim list
            """#
        let run = try await cli.run(["run", "--sim", "AAAA1111", "--no-boot", "-l", "MyApp tests", "--", "/bin/sh", "-c", script],
                              env: ["XQ": cli.xq])
        #expect(run.status == 0, "\(run.err)")
        #expect(run.err.contains("#1 MyApp tests: note simHeld: iPhone 17e is already borrowed by #1 MyApp tests, so it is used as it is"))
        let lines = run.out.split(separator: "\n").map(String.init)
        #expect(lines.first == Self.phone)
        #expect(lines.contains(Self.oldPhone))
        #expect(lines.contains { $0.hasPrefix("iPhone 17e (iOS 26.2) AAAA2222") && $0.contains("lent to #2 by hand in") })
        // Kept for the job's xq run, which has exited: it is returned
        let after = try await cli.run(["sim", "list"])
        #expect(after.out.contains("iPhone 17e (iOS 26.2) AAAA2222  shut down, free"))
        #expect(cli.state().leases.isEmpty)
    }

    @Test func aLoanOfThisShellIsUsedAsItIs() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let r = try await cli.shell(#"""
            "$XQ" sim take AAAA1111 -l Widgets --owner $$ --no-boot --no-wait || exit 9
            "$XQ" sim take AAAA1111 --no-wait
            """#)
        #expect(r.status == 0, "\(r.err)")
        #expect(r.out == Self.phone + "\n" + Self.phone + "\n")
        #expect(r.err.contains("#1 Widgets: note simHeld: iPhone 17e is already yours, so it is used as it is (it is returned with this loan)"))
        // Kept for the script, which has exited
        try await cli.eventually("the loan ends with its owner") { try await cli.run(["sim", "list"]).out.contains("AAAA1111  shut down, free") }
    }

    @Test func aWaitThatLostItsPlaceGetsInLineAgain() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let id = try await cli.lendElsewhere("iPhone 17e", label: "MyApp")
        let waiter = try await cli.background(["sim", "take", "iPhone 17e", "-l", "Widgets", "--no-boot"])
        defer { waiter.stop() }
        try await cli.eventually("it waits") { waiter.err.contains("waiting for iPhone 17e") }
        // An older xq rewrites the state without the wait (and without marking it withdrawn)
        try cli.edit { $0.simWaits.removeAll() }
        try await cli.eventually("it gets in line again") {
            waiter.err.contains("#2 lost its place in the line for iPhone 17e (an older xq rewrote the state); waiting again as #3")
        }
        try await cli.eventually("it waits again") { cli.state().simWaits.map(\.id) == [3] }
        #expect(try await cli.run(["sim", "give", "\(id)"]).status == 0)
        #expect(await waiter.finish() == 0, "\(waiter.err)")
        #expect(waiter.err.contains("Return it with: xq sim give 3"))
    }

    @Test func anAgentsTurnAboveThisShellIsNamed() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "slots": 2}"#)
        defer { cli.remove() }
        // An agent's turn (the MCP tool take) held by this test's process, with the iPhone
        try cli.edit { s in
            var take = Job(id: s.nextId, label: "agent work", cwd: cli.home.path, argv: [], wrapperPid: getpid(), sims: [Self.phone])
            take.phase = .running
            take.started = Date()
            take.agentTake = true
            s.nextId += 1
            s.jobs.append(take)
            s.leases.append(Lease(udid: Self.phone, name: "iPhone 17e", label: take.label, jobId: take.id, id: take.id))
        }
        let outside = try await cli.run(["sim", "take", "iPhone 17e", "--no-wait"])
        #expect(outside.status == 1)
        #expect(outside.err.contains("#1 agent work is an agent's turn held above this shell, and it has iPhone 17e; this waits for it. "
                                     + "If that turn is yours, use it as it is: XQ_JOB_ID=1 xq sim take \"iPhone 17e\" prints it at once"))
        let inside = try await cli.run(["sim", "take", "iPhone 17e", "--no-wait"], env: ["XQ_JOB_ID": "1"])
        #expect(inside.status == 0, "\(inside.err)")
        #expect(inside.out == Self.phone + "\n")
        #expect(inside.err.contains("#1 agent work: note simHeld: iPhone 17e is already borrowed by #1 agent work, so it is used as it is"))
    }
}
