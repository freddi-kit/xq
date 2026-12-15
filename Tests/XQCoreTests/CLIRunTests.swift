import Foundation
import Testing
@testable import XQCore

/// xq run, as a person or a script runs it: fake simulators, a scratch home, and small commands instead of
/// xcodebuild. A command line counts as xcodebuild when one of its words is "xcodebuild", so `/bin/sh -c <script>
/// xcodebuild -destination ...` is read as xcodebuild while only the script runs
@Suite(.serialized) struct CLIRunTests {
    static let phone = "AAAA1111-0000-0000-0000-000000000001"
    static let oldPhone = "AAAA2222-0000-0000-0000-000000000002"
    static let pad = "BBBB1111-0000-0000-0000-000000000003"
    /// Prints the simulators the job was given
    static let printSims = ["/bin/sh", "-c", #"echo "udid=$XQ_SIM_UDID udids=$XQ_SIM_UDIDS""#]

    @Test func runsTheCommandAndPassesItsExitStatusThrough() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let ok = try await cli.run(["run", "--no-auto-sim", "--", "/usr/bin/true"])
        #expect(ok.status == 0, "\(ok.err)")
        #expect(ok.err.contains("#1 true: starting"))
        #expect(ok.err.contains("#1 true: done"))

        let seven = try await cli.run(["run", "-l", "MyApp", "--no-auto-sim", "--no-nice", "--cores", "2", "--mem", "8GB", "--",
                                 "/bin/sh", "-c", "echo out; exit 7"])
        #expect(seven.status == 7)
        #expect(seven.out == "out\n")
        #expect(seven.err.contains("#2 MyApp: done"))

        // Without "--": the command starts at the first word that is not an option
        let bare = try await cli.run(["run", "--no-auto-sim", "false"])
        #expect(bare.status == 1)

        // The job's own number and the Xcode are in its environment; the job leaves the queue when it ends
        let env = try await cli.run(["run", "--no-auto-sim", "--", "/bin/sh", "-c", #"echo "$XQ_JOB_ID $DEVELOPER_DIR""#])
        #expect(env.status == 0)
        #expect(env.out.hasPrefix("4 /"))
        #expect(cli.state().jobs.isEmpty)
        #expect(cli.state().history.count == 4)
    }

    /// A command ended by a signal is stopped, not failed; xq run still exits with 128 + N
    @Test func aSignalStopsTheJob() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let term = try await cli.run(["run", "-l", "MyApp tests", "--no-auto-sim", "--", "/bin/sh", "-c", "kill -TERM $$"])
        #expect(term.status == 143)
        #expect(term.err.contains("#1 MyApp tests: done, stopped (SIGTERM)"), "\(term.err)")
        // A script whose command was stopped exits with 128 + N itself
        let script = try await cli.run(["run", "-l", "MyApp uitest", "--no-auto-sim", "--", "/bin/sh", "-c", "exit 130"])
        #expect(script.status == 130 && script.err.contains("#2 MyApp uitest: done, stopped (SIGINT)"))
        let crash = try await cli.run(["run", "-l", "MyApp crash", "--no-auto-sim", "--", "/bin/sh", "-c", "kill -SEGV $$"])
        #expect(crash.status == 139 && crash.err.contains("#3 MyApp crash: done, failed (SIGSEGV)"))
        let history = cli.state().history
        #expect(history.map(\.signal) == [SIGTERM, nil, SIGSEGV] && history.map(\.status) == [143, 130, 139])
        let text = try await cli.run(["history"])
        #expect(text.out.contains("stopped (SIGTERM)") && text.out.contains("stopped (SIGINT)") && text.out.contains("failed (SIGSEGV)"))
    }

    @Test func labelsComeFromTheCommand() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let r = try await cli.run(["run", "--no-auto-sim", "--", "/bin/sh", "-c", "exit 0", "xcodebuild", "-scheme", "MyApp", "build"])
        #expect(r.status == 0)
        #expect(r.err.contains("#1 sh MyApp build: starting"))
    }

    @Test func refusesWrongArguments() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let missing = try await cli.run(["run"])
        #expect(missing.status == 64)
        #expect(missing.err.contains("no command to run (xq run [options] -- <command>)"))
        let empty = try await cli.run(["run", "--"])
        #expect(empty.status == 64)
        let typo = try await cli.run(["run", "--lable", "MyApp", "make"])
        #expect(typo.status == 64)
        #expect(typo.err.contains("unknown option --lable before the command"))
        let cores = try await cli.run(["run", "--cores", "0", "--", "/usr/bin/true"])
        #expect(cores.status == 64)
        #expect(cores.err.contains("--cores must be a positive number"))
        let mem = try await cli.run(["run", "--mem", "lots", "--", "/usr/bin/true"])
        #expect(mem.status == 64)
        #expect(mem.err.contains("--mem must be a number of GB: lots"))
        let xcode = try await cli.run(["run", "--xcode", "/Applications/NoSuchXcode.app", "--no-auto-sim", "--", "/usr/bin/true"])
        #expect(xcode.status == 3)
        #expect(cli.state().jobs.isEmpty && cli.state().history.isEmpty)
    }

    @Test func helpShowsTheUsage() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        for args in [["run", "--help"], ["run", "-h"]] {
            let help = try await cli.run(args)
            #expect(help.status == 0)
            #expect(help.out.contains("xq run [options] -- <command>"))
            #expect(help.out.contains("note simUnknown:"))
            #expect(help.out.contains("--no-auto-sim"))
        }
        // After "--", --help belongs to the command
        let passed = try await cli.run(["run", "--no-auto-sim", "--", "/bin/echo", "--help"])
        #expect(passed.out == "--help\n")
    }

    @Test func notesWhenItCannotTellTheSimulators() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let script = try await cli.run(["run", "--", "/usr/bin/true"])
        #expect(script.status == 0)
        #expect(script.err.contains("#1 true: note simUnknown: true is not xcodebuild, so xq cannot tell which simulators it uses and borrows none."))
        #expect(script.err.contains("--no-auto-sim hides this note"))

        let tests = try await cli.run(["run", "--", "/bin/sh", "-c", "exit 0", "xcodebuild", "test"])
        #expect(tests.err.contains("note simUnknown: xcodebuild runs tests without -destination"))
        // A build without -destination uses no simulator
        let build = try await cli.run(["run", "--", "/bin/sh", "-c", "exit 0", "xcodebuild", "build"])
        #expect(!build.err.contains("note "))

        let unmatched = try await cli.run(["run", "--", "/bin/sh", "-c", "exit 0", "xcodebuild", "-destination",
                                     "platform=iOS Simulator,name=iPhone 1", "test"])
        #expect(unmatched.err.contains("note simUnknown: no simulator of this Mac matches -destination platform=iOS Simulator,name=iPhone 1"))

        let quiet = try await cli.run(["run", "--no-auto-sim", "--", "/usr/bin/true"])
        #expect(quiet.status == 0)
        #expect(!quiet.err.contains("note "))
    }

    @Test func simBorrowsByNameAndBootsIt() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let r = try await cli.run(["run", "--sim", "iPhone 17e", "-l", "MyApp tests", "--"] + Self.printSims)
        #expect(r.status == 0, "\(r.err)")
        #expect(r.out == "udid=\(Self.phone) udids=\(Self.phone)\n")
        #expect(r.err.contains("#1 MyApp tests: booting iPhone 17e"))
        #expect(r.err.contains("simulators AAAA1111"))
        #expect(!r.err.contains("note "))
        #expect(cli.booted(Self.phone))
        // Given back when the job ends
        #expect(cli.state().leases.isEmpty)
    }

    @Test func simTakesUDIDsAndPrefixesWithoutBooting() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let r = try await cli.run(["run", "--sim", "AAAA2222", "--sim", Self.pad, "--sim", "aaaa2222", "--no-boot", "--"] + Self.printSims)
        #expect(r.status == 0, "\(r.err)")
        #expect(r.out == "udid=\(Self.oldPhone) udids=\(Self.oldPhone),\(Self.pad)\n")
        #expect(!r.err.contains("booting"))
        #expect(r.err.contains("simulators AAAA2222, BBBB1111"))
        #expect(!cli.booted(Self.oldPhone))
    }

    @Test func simAllBorrowsEveryOneButBootsNone() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "neverUse": ["\#(Self.pad)"]}"#)
        defer { cli.remove() }
        let r = try await cli.run(["run", "--sim", "all", "--"] + Self.printSims)
        #expect(r.status == 0, "\(r.err)")
        #expect(r.err.contains("all 2 simulators"))
        #expect(!r.err.contains("booting"))
        #expect(r.out.contains(Self.phone) && r.out.contains(Self.oldPhone) && !r.out.contains(Self.pad))
        #expect(!cli.booted(Self.phone))
    }

    @Test func simRefusesUnknownAndNeverLentOnes() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "neverUse": ["\#(Self.pad)"]}"#)
        defer { cli.remove() }
        let unknown = try await cli.run(["run", "--sim", "iPhone 1", "--", "/usr/bin/true"])
        #expect(unknown.status == 2)
        #expect(unknown.err.contains("no such simulator: iPhone 1 (see xq sim list)"))
        let never = try await cli.run(["run", "--sim", "BBBB1111", "--", "/usr/bin/true"])
        #expect(never.status == 1)
        #expect(never.err.contains("iPad Pro 11-inch (M5) (BBBB1111) is never lent (neverUse in the config)"))
        #expect(cli.state().jobs.isEmpty)
    }

    @Test func destinationNamesTheSimulatorsToBorrow() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "neverUse": ["\#(Self.pad)"]}"#)
        defer { cli.remove() }
        let byName = try await cli.run(["run", "--no-boot", "--"] + Self.printSims
                                 + ["xcodebuild", "-destination", "platform=iOS Simulator,name=iPhone 17e,OS=26.2", "test"])
        #expect(byName.status == 0, "\(byName.err)")
        #expect(byName.out == "udid=\(Self.oldPhone) udids=\(Self.oldPhone)\n")
        #expect(byName.err.contains("#1 sh test: borrows iPhone 17e from -destination (--no-auto-sim borrows none)"))

        let byId = try await cli.run(["run", "--no-boot", "--"] + Self.printSims
                               + ["xcodebuild", "-destination=platform=iOS Simulator,id=\(Self.phone)", "test"])
        #expect(byId.out == "udid=\(Self.phone) udids=\(Self.phone)\n")

        let never = try await cli.run(["run", "--"] + Self.printSims
                                + ["xcodebuild", "-destination", "platform=iOS Simulator,id=\(Self.pad)", "test"])
        #expect(never.status == 0)
        #expect(never.out == "udid= udids=\n")
        #expect(never.err.contains("note simNeverLent: iPad Pro 11-inch (M5) (BBBB1111) in -destination is never lent (neverUse in the config), so it is not borrowed"))

        let off = try await cli.run(["run", "--no-auto-sim", "--"] + Self.printSims
                              + ["xcodebuild", "-destination", "platform=iOS Simulator,name=iPhone 17e", "test"])
        #expect(off.out == "udid= udids=\n")
        #expect(!off.err.contains("borrows"))
    }

    @Test func waitsForASimulatorLentToSomeoneElse() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        // Lent to another shell (which has exited; the loan has no owner, so it lasts its minutes)
        let take = try await cli.shell(#""$XQ" sim take AAAA1111 -l Widgets --no-boot --no-wait"#)
        #expect(take.status == 0, "\(take.err)")
        let job = try await cli.background(["run", "--sim", "AAAA1111", "--no-boot", "-l", "MyApp tests", "--"] + Self.printSims)
        defer { job.stop() }
        try await cli.eventually("the job waits for it") { job.err.contains("#2 MyApp tests: waiting (place 1 of 1): simulator iPhone 17e is lent to #1 Widgets") }
        #expect(job.err.contains("#2 MyApp tests: note simLent: iPhone 17e is lent to #1 Widgets, so the job waits for it. "
                                 + "If that loan is yours, run inside it (XQ_JOB_ID=1 xq run ...) or give it back (xq sim give 1)"))
        #expect(try await cli.run(["sim", "give", "1"]).status == 0)
        #expect(await job.finish() == 0, "\(job.err)")
        #expect(job.out == "udid=\(Self.phone) udids=\(Self.phone)\n")
    }

    @Test func aLoanOfThisShellIsTheJobsAsItIs() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let r = try await cli.shell(#"""
            "$XQ" sim take AAAA1111 -l Widgets --owner $$ --no-boot --no-wait > /dev/null || exit 9
            "$XQ" run --sim AAAA1111 -l MyApp -- /bin/sh -c 'echo "udid=$XQ_SIM_UDID"'
            "$XQ" run -l Sketchbook -- /bin/sh -c 'echo "udid=$XQ_SIM_UDID"' xcodebuild -destination "platform=iOS Simulator,name=iPhone 17e" test
            """#)
        #expect(r.status == 0, "\(r.err)")
        #expect(r.out == "udid=\(Self.phone)\nudid=\(Self.phone)\n")
        #expect(r.err.contains("#2 MyApp: note simHeld: iPhone 17e is already yours (lent to #1 Widgets), so the job uses it as it is"))
        #expect(r.err.contains("#3 Sketchbook: note simHeld: iPhone 17e is already yours (lent to #1 Widgets), so the job uses it as it is"))
        #expect(!r.err.contains("waiting"))
    }

    @Test func insideAJobItRunsAtOnce() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let script = #"""
            "$XQ" run --sim AAAA1111 -- /bin/sh -c 'echo "inner $XQ_JOB_ID"' || exit 9
            "$XQ" run --sim AAAA2222 -- /usr/bin/true || exit 8
            "$XQ" run -- /usr/bin/true xcodebuild -destination "platform=iOS Simulator,name=iPhone 17e" test || exit 7
            "$XQ" sim take BBBB1111 --owner $$ --no-wait > /dev/null || exit 6
            "$XQ" run --sim BBBB1111 -- /bin/sh -c 'exit 3'
            """#
        let r = try await cli.run(["run", "--sim", "AAAA1111", "--no-boot", "-l", "Outer", "--", "/bin/sh", "-c", script],
                            env: ["XQ": cli.xq])
        #expect(r.status == 3, "\(r.err)")
        #expect(r.out == "inner 1\n")
        #expect(r.err.contains("#1 Outer: note simHeld: iPhone 17e is already borrowed by this job, so the command uses it as it is"))
        #expect(r.err.contains("#1 Outer: note simNotTaken: iPhone 17e is not one of this job's simulators, so it is used without being borrowed "
                               + "(borrow it for the job: xq run --sim \"iPhone 17e\")"))
        #expect(r.err.contains("#1 Outer: note simHeld: iPad Pro 11-inch (M5) is already yours (lent to #2 by hand in"))
        #expect(r.err.contains("so the command uses it as it is"))
        #expect(r.err.components(separatedBy: "inside #1 Outer, running without waiting").count == 5)
        #expect(r.err.contains("#1 Outer: done"))
        #expect(cli.state().jobs.isEmpty)
    }

    @Test func insideATakeItRunsAtOnceWithTheTakesSimulators() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let r = try await cli.shell(#"""
            "$XQ" take -l "MyApp in Xcode" --sim AAAA1111 --no-boot > /dev/null || exit 9
            "$XQ" run -- /bin/sh -c 'echo "first $XQ_JOB_ID $XQ_SIM_UDIDS"'
            "$XQ" run --sim AAAA2222 -- /usr/bin/true
            echo "second $?"
            "$XQ" run -- /bin/sh -c 'echo "third $XQ_SIM_UDID"' xcodebuild -destination "platform=iOS Simulator,name=iPhone 17e,OS=26.2" test
            "$XQ" run -- /bin/sh -c 'echo "fourth $XQ_SIM_UDID"' xcodebuild -destination "platform=iOS Simulator,name=iPhone 17e" test
            "$XQ" sim take BBBB1111 --owner $$ --no-wait > /dev/null || exit 8
            "$XQ" run --sim BBBB1111 -- /bin/sh -c 'echo "fifth $XQ_SIM_UDIDS"'
            "$XQ" give
            """#)
        #expect(r.status == 0, "\(r.err)")
        let lines = r.out.split(separator: "\n").map(String.init)
        #expect(lines == ["first 1 \(Self.phone)", "second 1", "third \(Self.phone)", "fourth \(Self.phone)", "fifth \(Self.pad)"])
        #expect(r.err.contains("inside #1 MyApp in Xcode, running without waiting"))
        #expect(r.err.contains("inside #1 MyApp in Xcode, which did not take iPhone 17e: give the turn back and take it with that simulator"))
        #expect(r.err.contains("#1 MyApp in Xcode: note simNotTaken: iPhone 17e is not one of this turn's simulators, so it is used "
                               + "without being borrowed (take the turn with it: xq take --sim \"iPhone 17e\")"))
        #expect(r.err.contains("#1 MyApp in Xcode: note simHeld: iPhone 17e is already borrowed by this turn, so the command uses it as it is"))
        #expect(r.err.contains("#1 MyApp in Xcode: note simHeld: iPad Pro 11-inch (M5) is already yours (lent to #2"))
        // Nothing is left inside the turn, and the turn is given back
        #expect(cli.state().jobs.isEmpty)
    }

    @Test func anAgentsTurnIsEnteredOnlyWithItsNumber() async throws {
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
            s.leases.append(Lease(udid: Self.phone, name: "iPhone 17e", label: take.label, jobId: take.id))
        }
        let outside = try await cli.run(["run", "--no-auto-sim", "--", "/usr/bin/true"], cwd: try cli.folder("Widgets"))
        #expect(outside.status == 0, "\(outside.err)")
        #expect(outside.err.contains("#1 agent work is an agent's turn held above this shell; this job waits in the queue. "
                                     + "If that turn is yours, run inside it with XQ_JOB_ID=1 xq run ..."))
        #expect(outside.err.contains("#2 true: starting"))

        let inside = try await cli.run(["run", "--"] + Self.printSims, env: ["XQ_JOB_ID": "1"])
        #expect(inside.status == 0, "\(inside.err)")
        #expect(inside.out == "udid=\(Self.phone) udids=\(Self.phone)\n")
        #expect(inside.err.contains("inside #1 agent work, running without waiting"))
        #expect(cli.state().jobs.first { $0.id == 1 }?.inside == [])
    }

    @Test func waitsBehindAJobForTheSameProject() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let app = try cli.folder("MyApp")
        let first = try await cli.background(["run", "-l", "First", "--no-auto-sim", "--", "/bin/sleep", "30"], cwd: app)
        defer { first.stop() }
        try await cli.eventually("the first runs") { cli.state().running.map(\.id) == [1] }
        let second = try await cli.background(["run", "-l", "Second", "--no-auto-sim", "--", "/bin/echo", "second"], cwd: app)
        defer { second.stop() }
        try await cli.eventually("the second waits") {
            second.err.contains("#2 Second: waiting (place 1 of 1): #1 First for the same project is running")
        }
        // --front goes before the second
        let third = try await cli.background(["run", "-l", "Third", "--front", "--no-auto-sim", "--", "/bin/echo", "third"], cwd: app)
        defer { third.stop() }
        try await cli.eventually("the third is first in line") { cli.state().waiting.map(\.id) == [3, 2] }
        try await cli.eventually("the third says so") { third.err.contains("#3 Third: waiting (place 1 of 2): #1 First for the same project is running") }
        try await cli.eventually("the second waits behind the third") { second.err.contains("#3 Third (MyApp) is waiting ahead") }

        // Ctrl-C while waiting withdraws the job
        second.signal(SIGINT)
        #expect(await second.finish() == 128 + SIGINT)
        #expect(second.err.contains("withdrew #2"))
        #expect(second.out.isEmpty)
        #expect(cli.state().waiting.map(\.id) == [3])

        // The first ends (SIGTERM goes to its command): the third runs
        first.signal(SIGTERM)
        #expect(await first.finish() == 128 + SIGTERM)
        #expect(first.err.contains("#1 First: done"))
        #expect(await third.finish() == 0, "\(third.err)")
        #expect(third.out == "third\n")
    }

    @Test func cancelOrRemovalWithdrawsAWaitingJob() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let app = try cli.folder("MyApp")
        let first = try await cli.background(["run", "-l", "First", "--no-auto-sim", "--", "/bin/sleep", "30"], cwd: app)
        defer { first.stop() }
        try await cli.eventually("the first runs") { cli.state().running.map(\.id) == [1] }

        let second = try await cli.background(["run", "-l", "Second", "--no-auto-sim", "--", "/bin/echo", "second"], cwd: app)
        defer { second.stop() }
        try await cli.eventually("the second waits") { cli.state().waiting.map(\.id) == [2] }
        let cancel = try await cli.run(["cancel", "2"])
        #expect(cancel.status == 0, "\(cancel.err)")
        #expect(await second.finish() == 128 + SIGTERM)
        #expect(second.err.contains("withdrew #2"))

        // Taken out of the queue by someone else (an older xq, the menu): it stops
        let third = try await cli.background(["run", "-l", "Third", "--no-auto-sim", "--", "/bin/echo", "third"], cwd: app)
        defer { third.stop() }
        try await cli.eventually("the third waits") { third.err.contains("#3 Third: waiting") }
        try cli.edit { s in s.jobs.removeAll { $0.id == 3 } }
        #expect(await third.finish() == 130)
        #expect(third.err.contains("#3 was withdrawn"))
        #expect(third.out.isEmpty)
    }

    @Test func borrowsASimulatorTheCommandTurnsOutToUse() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        // A shell whose arguments name simctl and a simulator, as a script that runs simctl does. xq looks every 5 s
        let job = try await cli.background(["run", "-l", "MyApp UI tests", "--", "/bin/sh", "-c", "sleep 30; exit 0", "simctl", "boot", Self.oldPhone])
        defer { job.stop() }
        try await cli.eventually("the job borrows it") {
            job.err.contains("#1 MyApp UI tests: note simFound: iPhone 17e is used by simctl in this job, so it is borrowed now, for the rest of the job")
        }
        #expect(cli.state().jobs.first { $0.id == 1 }?.sims == [Self.oldPhone])
        #expect(cli.state().leases.contains { $0.udid == Self.oldPhone && $0.jobId == 1 })
        // Its usage is measured too
        try await cli.eventually("its usage is measured") { cli.state().jobs.first { $0.id == 1 }?.usage != nil }
    }

    @Test func soloRunsAlone() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "slots": 2}"#)
        defer { cli.remove() }
        // Two jobs of different projects run at once with two slots
        let a = try await cli.background(["run", "-l", "MyApp", "--no-auto-sim", "--", "/bin/sleep", "30"], cwd: try cli.folder("MyApp"))
        defer { a.stop() }
        try await cli.eventually("MyApp runs") { cli.state().running.count == 1 }
        let b = try await cli.run(["run", "-l", "Widgets", "--no-auto-sim", "--", "/usr/bin/true"], cwd: try cli.folder("Widgets"))
        #expect(b.status == 0)
        #expect(!b.err.contains("waiting"))

        // A solo job waits until nothing else runs
        let solo = try await cli.background(["run", "-l", "Archive", "--solo", "--no-auto-sim", "--", "/bin/echo", "archived"],
                                      cwd: try cli.folder("Sketchbook"))
        defer { solo.stop() }
        try await cli.eventually("the solo job waits") { solo.err.contains("#3 Archive: waiting (place 1 of 1)") }
        #expect(cli.state().jobs.first { $0.id == 3 }?.solo == true)
        a.stop()
        #expect(await solo.finish() == 0, "\(solo.err)")
        #expect(solo.out == "archived\n")
    }
}
