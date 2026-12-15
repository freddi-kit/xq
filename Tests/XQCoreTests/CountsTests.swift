import Foundation
import Testing
@testable import XQCore

/// One count everywhere (Snapshot.counts): waits to borrow a simulator are listed and counted under Waiting, and a
/// simulator loan that a job uses is shown with that job instead of as one more thing
@Suite struct CountsTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)
    static let ios27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"

    let phone = Sim(udid: "FFFF0001-XQ", name: "iPhone 17e", runtime: CountsTests.ios27, booted: true)
    let pad = Sim(udid: "FFFF0002-XQ", name: "iPad mini", runtime: CountsTests.ios27, booted: true)
    let air = Sim(udid: "FFFF0003-XQ", name: "iPhone Air", runtime: CountsTests.ios27, booted: false)
    let pro = Sim(udid: "FFFF0004-XQ", name: "iPad Pro", runtime: CountsTests.ios27, booted: false)

    /// Fixed estimates, so the text does not depend on this Mac. Two simulators booted at most, and two are
    var config: Config {
        var c = Config()
        c.jobCores = 4
        c.jobGB = 6
        c.reserveGB = 4
        c.rampSeconds = 0
        c.maxBootedSimulators = 2
        return c
    }

    /// A busy Mac:
    /// - #1 is a loan of the iPhone 17e, and #3 MyApp UI tests uses it as it is (one test run under two numbers);
    ///   #5, which waits, uses it too;
    /// - #4 Widgets build runs, and its script borrowed the iPad Pro inside it (#9);
    /// - #2 is a loan nobody's job uses;
    /// - #6 and #7 wait for the iPhone 17e, and #8 waits for room to boot the iPhone Air
    func busy(_ now: Date) -> (State, ProcTable) {
        var s = State()
        let ago = { (seconds: Double) in now.addingTimeInterval(-seconds) }
        s.leases = [
            Lease(udid: phone.udid, name: phone.name, label: "MyApp UI sim", until: now.addingTimeInterval(3_000), since: ago(200),
                  ownerPid: 300, id: 1),
            Lease(udid: pad.udid, name: pad.name, label: "Sketchbook shots", since: ago(100), id: 2),
            Lease(udid: pro.udid, name: pro.name, label: "Widgets shots", since: ago(60), ownerPid: 102, id: 9),
        ]
        var tests = Job(id: 3, label: "MyApp UI tests", cwd: "/w/MyApp", argv: ["xcodebuild", "test"], wrapperPid: 101, sims: [],
                        created: ago(150))
        tests.loans = [phone.udid]
        let build = Job(id: 4, label: "Widgets build", cwd: "/w/Widgets", argv: ["Tools/build.sh"], wrapperPid: 102, sims: [],
                        created: ago(100))
        var again = Job(id: 5, label: "MyApp UI tests again", cwd: "/w/MyApp2", argv: ["xcodebuild", "test"], wrapperPid: 103,
                        sims: [], created: ago(90))
        again.loans = [phone.udid]
        s.jobs = [tests, build, again]
        Scheduler.start(3, in: &s, sims: [], now: ago(120))
        Scheduler.start(4, in: &s, sims: [], now: ago(90))
        s.simWaits = [
            SimWait(id: 7, udid: phone.udid, name: phone.name, label: "later", waiter: 300, owner: nil, minutes: 5, since: ago(90)),
            SimWait(id: 6, udid: phone.udid, name: phone.name, label: "Sketchbook screenshots", waiter: 300, owner: nil, minutes: 5,
                    since: ago(90)),
            SimWait(id: 8, udid: air.udid, name: air.name, label: "recording", waiter: 300, owner: nil, minutes: 5, since: ago(90)),
        ]
        s.nextId = 10
        let procs = ProcTable([101, 102, 103, 300].map { Proc(pid: $0, ppid: 1, args: "xq") })
        return (s, procs)
    }

    func snapshot(_ s: State, _ procs: ProcTable, now: Date) async -> Snapshot {
        await Snapshot.make(state: s, config: config, procs: procs, sims: [phone, pad, air, pro], resources: Self.roomy,
                            evaluatePolicy: false, now: now)
    }

    // MARK: The counts

    @Test func oneCountForEverything() async {
        let now = Date()
        let (s, procs) = busy(now)
        let snap = await snapshot(s, procs, now: now)
        let c = snap.counts
        #expect(c.running == 2 && c.outside == 0 && c.busy == 2)
        #expect(c.waitingJobs == 1 && c.waitingSimulators == 3 && c.waiting == 4)
        #expect(c.loans == 1 && c.loansWithJobs == 2, "#1 and #9 are parts of jobs; #2 stands alone")
        #expect(Format.waiting(c) == "4 (1 job, 3 simulators)")
        #expect(Format.summary(c) == "2 running · 4 waiting")
        #expect(Format.badge(c) == "2+4")
        // Listed by number, whichever simulator they wait for
        #expect(snap.simWaits.map(\.id) == [6, 7, 8])
        #expect(snap.loans(of: s.jobs[0]).map(\.id) == [1] && snap.loans(of: s.jobs[1]).map(\.id) == [9])
        #expect(snap.users(of: s.leases[0]).map(\.id) == [3, 5] && snap.users(of: s.leases[1]).isEmpty)
        #expect(!snap.idle)

        // Something outside xq counts once in the menu's "running", however many programs it is
        var outside = snap
        outside.foreign = [Proc(pid: 900, ppid: 1, args: "/usr/bin/xcodebuild build"), Proc(pid: 901, ppid: 1, args: "/bin/zsh uitest.sh")]
        #expect(outside.counts.outside == 2 && outside.counts.busy == 3)
        #expect(Format.summary(outside.counts) == "3 running · 4 waiting" && Format.badge(outside.counts) == "3+4")

        // Only a wait for a simulator: the queue of jobs is idle (xq wait does not wait for it), but it is counted
        var lone = State()
        lone.simWaits = [s.simWaits[2]]
        let quiet = await snapshot(lone, procs, now: now)
        #expect(quiet.idle && quiet.counts.waiting == 1 && quiet.counts.running == 0)
        #expect(Format.waiting(quiet.counts) == "1 (1 simulator)")
        #expect(Format.summary(quiet.counts) == "1 waiting" && Format.badge(quiet.counts) == "0+1")
    }

    @Test func theWordsForTheCounts() throws {
        var c = Snapshot.Counts()
        #expect(Format.waiting(c) == "none" && Format.summary(c) == "Idle" && Format.badge(c) == "")
        c.waitingJobs = 2
        c.waiting = 2
        #expect(Format.waiting(c) == "2", "only jobs: nothing to tell apart")
        c.running = 1
        c.waiting = 0
        #expect(Format.summary(c) == "1 running" && Format.badge(c) == "1")
        #expect(Format.plural(0, "job") == nil && Format.plural(1, "job") == "1 job" && Format.plural(3, "simulator") == "3 simulators")

        // The names a JSON output would use
        c.loans = 1
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(c)) as? [String: Int])
        #expect(json == ["running": 1, "outside": 0, "waiting": 0, "waitingJobs": 2, "waitingSimulators": 0, "loans": 1,
                         "loansWithJobs": 0])
        #expect(StatusReport.object(c) as? [String: Int] == json)
        #expect(try JSONDecoder().decode(Snapshot.Counts.self, from: JSONEncoder().encode(c)) == c)
    }

    // MARK: xq status

    @Test func statusListsSimulatorWaitsUnderWaitingAndLoansWithTheirJobs() async throws {
        let now = Date()
        let (s, procs) = busy(now)
        let snap = await snapshot(s, procs, now: now)
        let report = Format.report(snap)
        let lines = report.components(separatedBy: "\n")

        #expect(lines.contains("Running: 2"), "\(report)")
        #expect(lines.contains("  #3 MyApp UI tests (MyApp)  2 min  pid -  iPhone 17e (uses loan #1)"), "\(report)")
        #expect(lines.contains("  #4 Widgets build (Widgets)  1 min  pid -  iPad Pro (uses loan #9)"), "\(report)")

        // The jobs in queue order, then the waits for a simulator by number
        let waiting = try #require(lines.firstIndex(of: "Waiting: 4 (1 job, 3 simulators)"), "\(report)")
        #expect(lines[waiting + 1] == "  #5 MyApp UI tests again (MyApp2)  waiting 1 min  iPhone 17e (uses loan #1)", "\(report)")
        let first = try #require(lines.firstIndex { $0.hasPrefix("  #6 ") }, "\(report)")
        #expect(first > waiting + 1 && first < (lines.firstIndex(of: "Simulators:") ?? 0), "after the jobs, before Simulators")
        #expect(Array(lines[first...].prefix(6)) == [
            "  #6 Sketchbook screenshots  waiting 1 min for iPhone 17e (place 1 of 2)",
            "      why: lent to #1 MyApp UI sim",
            "  #7 later  waiting 1 min for iPhone 17e (place 2 of 2)",
            "      why: lent to #1 MyApp UI sim",
            "  #8 recording  waiting 1 min for iPhone Air",
            "      why: booting it waits for room: 2 of at most 2 simulators are booted (maxBootedSimulators)",
        ], "\(report)")

        // Under Simulators the loan names the jobs that use it, and still who waits for it
        #expect(lines.contains("  iPhone 17e (iOS 27.0) FFFF0001  booted, lent to #1 MyApp UI sim (ends in 49 min), "
                               + "give back with xq sim give 1, used by #3 MyApp UI tests, #5 MyApp UI tests again (waiting), waiting: #6 Sketchbook screenshots, #7 later"),
                "\(report)")
        #expect(lines.contains("  iPad mini (iOS 27.0) FFFF0002  booted, lent to #2 Sketchbook shots, give back with xq sim give 2"), "\(report)")
        #expect(lines.contains("  iPad Pro (iOS 27.0) FFFF0004  shut down, lent to #9 Widgets shots, give back with xq sim give 9, "
                               + "used by #4 Widgets build"), "\(report)")

        // An admitted wait shows its admit, as a job does. With nothing in its way it is lent at its next check
        var admitted = s
        admitted.simWaits[2].decision = .init(kind: .admit, reason: "small", by: "menu")
        let after = Format.report(await snapshot(admitted, procs, now: now)).components(separatedBy: "\n")
        let i = after.firstIndex(of: "  #8 recording  waiting 1 min for iPhone Air")
        #expect(i.map { after[$0 + 1] } == "      admitted (menu): small", "\(after)")
        #expect(Format.simWaitLines(admitted.simWaits[2], in: snap, now: now).first == "#8 recording  waiting 1 min for iPhone Air")
    }

    /// Jobs only, as before: the heading has the number and nothing to tell apart
    @Test func headingsWithoutSimulatorWaits() async {
        let now = Date()
        var (s, procs) = busy(now)
        s.simWaits = []
        let lines = Format.report(await snapshot(s, procs, now: now)).components(separatedBy: "\n")
        #expect(lines.contains("Running: 2") && lines.contains("Waiting: 1"))
        let idle = Format.report(await snapshot(State(), procs, now: now)).components(separatedBy: "\n")
        #expect(idle.contains("Running: none") && idle.contains("Waiting: none"))
    }

    // MARK: Which loans a job uses

    @Test func whichLoansAJobUses() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var job = Job(id: 2, label: "MyApp UI tests", cwd: "/w/MyApp", argv: ["xcodebuild", "test"], wrapperPid: 101, sims: [],
                      created: t0)
        job.loans = ["S1"]
        let found = Lease(udid: "S1", name: "iPhone 17e", label: "MyApp UI sim", since: t0.addingTimeInterval(-10), id: 1)
        var s = State()
        s.jobs = [job]
        #expect(s.uses(job, found), "as it is (Job.loans), also while the job waits")
        // The same simulator lent again after the job came in is not the loan the job found
        var later = found
        later.since = t0.addingTimeInterval(5)
        later.id = 5
        #expect(!s.uses(job, later))
        // A job's own lease, and the one xq holds while it shuts a simulator down, are not loans
        var own = found
        own.jobId = 2
        var closing = found
        closing.shutdown = true
        #expect(!s.uses(job, own) && !s.uses(job, closing))

        // Borrowed inside the job (its owner is the job's xq run): only once the job runs, and only after it started
        let inside = Lease(udid: "S2", name: "iPad mini", label: "shots", since: t0.addingTimeInterval(30), ownerPid: 101, id: 4)
        #expect(!s.uses(job, inside), "the job only waits")
        Scheduler.start(2, in: &s, sims: [], now: t0.addingTimeInterval(20))
        let running = s.jobs[0]
        #expect(s.uses(running, inside))
        var before = inside
        before.since = t0.addingTimeInterval(10)
        #expect(!s.uses(running, before), "this owner's loan from before the job started is used only if the job says so")
        var other = inside
        other.ownerPid = 999
        #expect(!s.uses(running, other))
        // An agent's turn is owned by a process that may run other agents too
        var turn = running
        turn.agentTake = true
        turn.loans = []
        #expect(!s.uses(turn, inside))

        s.leases = [own, closing, found, inside, later]
        #expect(s.loans.map(\.id) == [1, 4, 5], "without the job's lease and xq's")
        #expect(s.loans(usedBy: running).map(\.id) == [1, 4])
        #expect(s.users(of: found).map(\.id) == [2] && s.users(of: later).isEmpty)
        // A loan from an older version has no number: the label stands in
        #expect(Format.loanUse(found) == "iPhone 17e (uses loan #1)")
        #expect(Format.loanUse(Lease(udid: "S1", name: "iPhone 17e", label: "by hand")) == "iPhone 17e (uses loan by hand)")
    }

    // MARK: The same words everywhere

    /// Why a wait for a simulator waits reads the same in xq status, xq sim take, the menu and the MCP tools
    @Test func whyAWaitWaits() {
        let lease = Lease(udid: "S1", name: "iPhone 17e", label: "MyApp")
        #expect(Lending.Step.lent(lease).why == nil && Lending.Step.gone.why == nil)
        let lent = Lending.Step.waiting("lent to #4 MyApp UI tests").why
        #expect(lent?.kind == "simulator" && lent?.text == "lent to #4 MyApp UI tests")
        let room = Lending.Step.room(.awaitingAgent(7, nil)).why
        #expect(room?.kind == "awaitingAgent")
        #expect(room?.text == "booting it waits for room: waiting for an agent to admit it (xq admit 7, or the MCP tool admit)")
    }

    /// The MCP tool status: the counts, the waits for a simulator, a job's loans and a loan's jobs
    @Test func mcpStatusHasTheCountsAndTheWaits() async throws {
        let now = Date()
        let (s, procs) = busy(now)
        let snap = await snapshot(s, procs, now: now)
        let answer = XQMCP.status(snap, history: 0, now: now)
        #expect(answer.text.contains("\nWaiting: 4 (1 job, 3 simulators)\n"), "the text is xq status")
        let json = answer.json
        #expect(json["counts"] as? [String: Int] == ["running": 2, "outside": 0, "waiting": 4, "waitingJobs": 1,
                                                     "waitingSimulators": 3, "loans": 1, "loansWithJobs": 2])
        // The jobs stay under "waiting"; the waits for a simulator have their own list
        #expect((json["waiting"] as? [[String: Any]])?.map { $0["id"] as? Int } == [5])
        let waits = try #require(json["simulatorWaits"] as? [[String: Any]])
        #expect(waits.map { $0["id"] as? Int } == [6, 7, 8])
        #expect(waits.map { $0["position"] as? Int } == [1, 2, 1])
        #expect(waits[0]["label"] as? String == "Sketchbook screenshots" && waits[0]["waitedSeconds"] as? Int == 90)
        #expect(waits[0]["simulator"] as? [String: String] == ["name": "iPhone 17e", "udid": phone.udid])
        let lent = try #require(waits[0]["blocker"] as? [String: Any])
        #expect(lent["kind"] as? String == "simulator" && lent["text"] as? String == "lent to #1 MyApp UI sim")
        #expect(lent["admitWouldHelp"] as? Bool == false)
        // As sim_take says it: the kind of a job's blocker, and "booting it waits for room"
        let room = try #require(waits[2]["blocker"] as? [String: Any])
        #expect(room["kind"] as? String == "booted" && room["admitWouldHelp"] as? Bool == true)
        #expect(room["text"] as? String == "booting it waits for room: 2 of at most 2 simulators are booted (maxBootedSimulators)")
        #expect(waits[2]["admitted"] == nil && waits[2]["agent"] == nil)

        // A job lists the loans it uses, and the loan names the jobs
        let running = try #require(json["running"] as? [[String: Any]])
        let loans = try #require(running[0]["loans"] as? [[String: Any]])
        #expect(loans.count == 1 && loans[0]["id"] as? Int == 1 && loans[0]["label"] as? String == "MyApp UI sim")
        #expect(loans[0]["name"] as? String == "iPhone 17e" && loans[0]["udid"] as? String == phone.udid)
        #expect(((json["waiting"] as? [[String: Any]])?.first?["loans"] as? [[String: Any]])?.first?["id"] as? Int == 1)
        let sims = try #require(json["simulators"] as? [[String: Any]])
        let byUDID = Dictionary(uniqueKeysWithValues: sims.compactMap { o in (o["udid"] as? String).map { ($0, o) } })
        #expect((byUDID[phone.udid]?["lease"] as? [String: Any])?["usedBy"] as? [Int] == [3, 5])
        #expect((byUDID[pad.udid]?["lease"] as? [String: Any])?["usedBy"] == nil, "nobody's job uses it")
        #expect((byUDID[phone.udid]?["waiting"] as? [[String: Any]])?.map { $0["id"] as? Int } == [6, 7])

        // An admitted wait of an agent says so
        var admitted = s
        admitted.simWaits[2].decision = .init(kind: .admit, reason: nil, by: "MCP")
        admitted.simWaits[2].agent = true
        let w = XQMCP.simWaitJSON(admitted.simWaits[2], in: await snapshot(admitted, procs, now: now), now: now)
        #expect(w["admitted"] as? Bool == true && w["agent"] as? Bool == true && w["blocker"] == nil)
    }
}

/// The same through the command line: one test run under two numbers (a loan, then a job that uses it), a waiting
/// job and a wait for the simulator
@Suite(.serialized) struct CLICountsTests {
    @Test func statusCountsSimulatorWaitsAndShowsALoanWithItsJob() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "policy": "agent", "slots": 1}"#)
        defer { cli.remove() }
        // A script borrows the simulator (#1), then runs its tests (#2), which use the loan as it is
        let script = try await cli.launch("/bin/sh", ["-c", CLI.ownShell(#"""
            "$XQ" sim take AAAA1111 -l "MyApp UI sim" --owner $$ --no-boot --no-wait > /dev/null || exit 9
            "$XQ" run --sim AAAA1111 --no-boot -l "MyApp UI tests" -- sleep 30
            """#)], cwd: try cli.folder("MyApp"))
        defer { script.stop() }
        try await cli.eventually("#2 runs") { cli.state().running.contains { $0.id == 2 } }
        let build = try await cli.background(["run", "--label", "Widgets", "--", "sleep", "30"], cwd: try cli.folder("Widgets"))
        defer { build.stop() }
        try await cli.eventually("#3 waits") { cli.state().waiting.contains { $0.id == 3 } }
        let shots = try await cli.background(["sim", "take", "AAAA1111", "--label", "Sketchbook shots", "--no-boot"])
        defer { shots.stop() }
        try await cli.eventually("#4 waits for the simulator") { cli.state().simWaits.contains { $0.id == 4 } }

        let r = try await cli.run(["status"])
        #expect(r.status == 0)
        let lines = r.out.components(separatedBy: "\n")
        #expect(r.out.contains("\nRunning: 1\n  #2 MyApp UI tests (MyApp)  "), "\(r.out)")
        #expect(lines.first { $0.hasPrefix("  #2 ") }?.hasSuffix("  iPhone 17e (uses loan #1)") == true, "\(r.out)")
        #expect(r.out.contains("\nWaiting: 2 (1 job, 1 simulator)\n  #3 Widgets (Widgets)  waiting "), "\(r.out)")
        #expect(lines.first { $0.hasPrefix("  #4 Sketchbook shots  waiting ") }?.hasSuffix(" for iPhone 17e") == true, "\(r.out)")
        #expect(r.out.contains("\n      why: lent to #1 MyApp UI sim\n"), "\(r.out)")
        let sim = try #require(lines.first { $0.contains("AAAA1111") })
        #expect(sim.contains("lent to #1 MyApp UI sim (ends in ") && sim.hasSuffix("), give back with xq sim give 1, used by #2 MyApp UI tests, waiting: #4 Sketchbook shots"),
                "\(sim)")

        // The same as JSON (#28): only JSON on stdout, with the same numbers
        let json = try await cli.run(["status", "--json"])
        #expect(json.status == 0 && json.err.isEmpty, "\(json.err)")
        let report = try StatusReport.decoder.decode(StatusReport.self, from: Data(json.out.utf8))
        #expect(report.schema == StatusReport.schemaVersion && report.policy == "agent")
        #expect(report.counts.running == 1 && report.counts.waiting == 2 && report.counts.waitingJobs == 1)
        #expect(report.counts.waitingSimulators == 1 && report.counts.loans == 0 && report.counts.loansWithJobs == 1)
        #expect(report.running.map(\.id) == [2] && report.running[0].loans?.map(\.id) == [1])
        #expect(report.waiting.map(\.job.id) == [3] && report.waiting[0].blocker?.kind == "awaitingAgent")
        #expect(report.simulatorWaits.map(\.id) == [4] && report.simulatorWaits[0].blocker?.text == "lent to #1 MyApp UI sim")
        let phone = try #require(report.simulators?.first { $0.udid.hasPrefix("AAAA1111") })
        #expect(phone.lease?.id == 1 && phone.lease?.usedBy == [2] && phone.waiting?.map(\.id) == [4])
        #expect(sim.hasSuffix(phone.status), "the simulator's words are the text's")
        let sims = try await cli.run(["sim", "list", "--json"])
        let list = try StatusReport.decoder.decode(SimListReport.self, from: Data(sims.out.utf8))
        #expect(sims.err.isEmpty && list.simulators.count == CLI.fakeSims.count && list.booted == 1)
        #expect(list.simulators.first { $0.udid == phone.udid }?.lease == phone.lease)
        let history = try await cli.run(["history", "--json"])
        #expect(history.err.isEmpty, "no 'no history yet' with --json")
        #expect(try StatusReport.decoder.decode(HistoryReport.self, from: Data(history.out.utf8)).jobs.isEmpty)

        // xq wait waits for the jobs, and says so: the wait for the simulator is not one of them
        let wait = try await cli.background(["wait", "--settle", "0"])
        defer { wait.stop() }
        try await cli.eventually("xq wait says what it waits for") { wait.err.contains("[xq] waiting: ") }
        #expect(wait.err.hasPrefix("[xq] waiting: #2 MyApp UI tests, 1 job waiting\n"), "\(wait.err)")

        // The script's shell does not pass a signal on, so its job is stopped by number
        #expect(try await cli.run(["cancel", "2"]).status == 0)
    }
}
