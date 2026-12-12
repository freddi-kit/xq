import Foundation
import MCP
import Testing
@testable import XQCore

/// What waits for an admit under the agent policy, whose it is, and the call that waits for it to change
/// (AdmitWaits, the MCP tool wait_for_admit)
@Suite struct AdmitWaitsTests {
    static let roomy = AdmitHoldTests.roomy
    static let iPhone = Sim(udid: "AAAA1111-0000-0000-0000-000000000001", name: "iPhone 17e",
                            runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false)

    var agent: Config {
        var c = Config()
        c.policy = "agent"
        c.watch = ["no-such-process"]
        return c
    }

    /// A process tree for the tests: pid → (parent, name). Missing pids have exited
    static func lineage(_ tree: [Int32: (Int32, String)]) -> AdmitWaits.Lineage {
        AdmitWaits.Lineage(parent: { tree[$0]?.0 }, name: { tree[$0]?.1 })
    }

    /// An agent (80) under an editor (70); its shells 90 and 91; xq runs 101, 102, 103 and an MCP server 104 under it.
    /// A person's terminal: Terminal (60), login (61), zsh (62), and xq run 201. xq run 301 has lost its shell
    static let tree = lineage([
        70: (1, "Code"), 80: (70, "claude"), 90: (80, "zsh"), 91: (80, "zsh"),
        101: (90, "xq"), 102: (91, "xq"), 103: (91, "xq"), 104: (80, "xq"), 110: (90, "xq"),
        60: (1, "Terminal"), 61: (60, "login"), 62: (61, "zsh"), 201: (62, "xq"),
        301: (1, "xq"),
    ])

    /// #1 runs (xq run 101), #2 waits at the head (102), #3 waits behind it (103)
    func queue(now: Date) -> State {
        var s = State()
        s.jobs = [(1, "Widgets tests", 101), (2, "MyApp sample build", 102), (3, "Sketchbook build", 103)].map { id, l, p in
            Job(id: id, label: l, cwd: "/Users/u/\(l.split(separator: " ")[0])", argv: ["xcodebuild", "build"],
                wrapperPid: Int32(p), sims: [], created: now.addingTimeInterval(-200))
        }
        s.nextId = 4
        Scheduler.start(1, in: &s, sims: [], now: now.addingTimeInterval(-180))
        s.jobs[1].agentWaitSince = now.addingTimeInterval(-120)
        return s
    }

    func picture(_ s: State, config: Config? = nil, simSteps: [Int: Lending.Step] = [:], sims: [Sim] = [],
                 now: Date) -> AdmitWaits.Picture {
        let c = config ?? agent
        let procs = ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") })
        let head = s.waiting.first.flatMap {
            Scheduler.blocker(for: $0.id, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now)
        }
        return AdmitWaits.Picture(state: s, config: c, headBlocker: head, simSteps: simSteps, sims: sims, taken: now)
    }

    let me = AdmitWaits.Scope(anchor: 80)

    // MARK: What waits

    @Test func onlyTheHeadOfTheQueueWaitsForAnAdmit() {
        let now = Date()
        let s = queue(now: now)
        let p = picture(s, now: now)
        #expect(p.headBlocker == .awaitingAgent(2, nil))
        let items = AdmitWaits.items(state: s, headBlocker: p.headBlocker, simSteps: [:], now: now)
        #expect(items == [AdmitWaits.Item(id: 2, kind: .job, label: "MyApp sample build", project: "MyApp",
                                          since: now.addingTimeInterval(-120), waiter: 102)])
        #expect(items[0].text(now: now) == "#2 MyApp sample build (2 min)")
        // Held: it waits for the hold, not for an admit
        var held = s
        held.decide(2, .init(kind: .hold, reason: "later", by: "test"))
        #expect(AdmitWaits.items(state: held, headBlocker: picture(held, now: now).headBlocker, simSteps: [:]).isEmpty)
        // Admitted: nothing more to admit
        var admitted = s
        admitted.decide(2, .init(kind: .admit, reason: nil, by: "test"))
        #expect(AdmitWaits.items(state: admitted, headBlocker: picture(admitted, now: now).headBlocker, simSteps: [:]).isEmpty)
        // A turn, and the time the built-in rule takes over
        var turn = s
        turn.jobs[1].argv = []
        let t = AdmitWaits.items(state: turn, headBlocker: .awaitingAgent(2, 75), simSteps: [:], now: now)
        #expect(t.first?.kind == .turn)
        #expect(t.first?.text(now: now) == "#2 MyApp sample build (turn, 2 min, the built-in rule decides in 1 min)")
        let json = t[0].json(now: now)
        #expect(json["kind"] as? String == "turn" && json["seconds"] as? Int == 120 && json["builtinRuleInSeconds"] as? Int == 75)
        // Under another policy, nothing waits for an admit
        #expect(AdmitWaits.items(state: s, headBlocker: picture(s, config: Config(), now: now).headBlocker, simSteps: [:]).isEmpty)
    }

    @Test func aSimulatorBootWaitsForAnAdmit() {
        let now = Date()
        var s = queue(now: now)
        var w = SimWait(id: 4, udid: Self.iPhone.udid, name: "iPhone 17e", label: "Sketchbook screenshots", waiter: 110,
                        owner: nil, minutes: 60, since: now.addingTimeInterval(-50))
        w.agentWaitSince = now.addingTimeInterval(-40)
        s.simWaits = [w]
        let steps: [Int: Lending.Step] = [4: .room(.awaitingAgent(4, nil))]
        let items = AdmitWaits.items(state: s, headBlocker: .awaitingAgent(2, nil), simSteps: steps, now: now)
        #expect(items.map(\.id) == [2, 4])
        #expect(items[1].kind == .boot && items[1].simulator == "iPhone 17e")
        #expect(items[1].text(now: now) == "#4 iPhone 17e boot for Sketchbook screenshots (40 sec)")
        // Waiting for the simulator itself, or for the machine, is not waiting for an admit
        #expect(AdmitWaits.items(state: s, headBlocker: nil, simSteps: [4: .waiting("lent to #9 shots")]).isEmpty)
        #expect(AdmitWaits.items(state: s, headBlocker: nil, simSteps: [4: .room(.ramp(30))]).isEmpty)
    }

    @Test func statusStartsWithWhatWaitsForAnAdmit() async throws {
        let now = Date()
        let s = queue(now: now)
        let procs = ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") })
        let snap = await Snapshot.make(state: s, config: agent, procs: procs, sims: [], resources: Self.roomy, now: now)
        #expect(snap.admitWaits.map(\.id) == [2])
        let report = Format.report(snap)
        #expect(report.hasPrefix("Waiting for an admit: #2 MyApp sample build (2 min)\nMachine: "))
        #expect(!Format.report(snap, admitLine: false).contains("Waiting for an admit"))
        let mcp = XQMCP.status(snap, history: 5, now: now)
        #expect(mcp.text.hasPrefix("Waiting for an admit: #2 MyApp sample build (2 min)\nxq \(XQVersion.current) (MCP server)\nMachine: "))
        let items = try #require(mcp.json["waitingForAdmit"] as? [[String: Any]])
        #expect(items.map { $0["id"] as? Int } == [2])
        _ = try XQMCP.value(mcp.json)
        // The same list in xq status --json (StatusReport), with the words of the text
        let json = try #require(StatusReport(snap, now: now).waitingForAdmit?.first)
        #expect(json.kind == "job" && json.project == "MyApp" && json.seconds == 120 && json.text == "#2 MyApp sample build (2 min)")
        #expect(items[0]["text"] as? String == json.text && items[0]["kind"] as? String == "job")
        #expect(try StatusReport.decoder.decode(StatusReport.self, from: Data(try StatusReport.text(StatusReport(snap, now: now)).utf8))
                .waitingForAdmit?.map(\.id) == [2])

        // Nothing waits: said so, under the agent policy only
        let idle = await Snapshot.make(state: State(), config: agent, procs: ProcTable([]), sims: [], resources: Self.roomy, now: now)
        #expect(AdmitWaits.line(idle) == "Waiting for an admit: none")
        let cores = await Snapshot.make(state: s, config: Config(), procs: procs, sims: [], resources: Self.roomy, now: now)
        #expect(AdmitWaits.line(cores) == nil && !Format.report(cores).contains("Waiting for an admit"))
        #expect(XQMCP.status(cores, history: 0, now: now).json["waitingForAdmit"] == nil)
        #expect(StatusReport(cores, now: now).waitingForAdmit == nil, "left out under another policy")
        // A wait for a simulator, without the simulators listed, is not checked
        var withWait = State()
        withWait.simWaits = [SimWait(id: 1, udid: Self.iPhone.udid, name: "iPhone 17e", label: "x", waiter: 1, owner: nil, minutes: 1)]
        let unlisted = await Snapshot.make(state: withWait, config: agent, procs: ProcTable([]), sims: [], resources: Self.roomy, now: now)
        #expect(AdmitWaits.line(unlisted) == "Waiting for an admit: none (simulator boots not checked)")
    }

    // MARK: Whose

    @Test func theCallerIsTheFirstProcessAboveThatIsNotAShell() {
        #expect(AdmitWaits.Scope.caller(of: 110, lineage: Self.tree) == AdmitWaits.Scope(anchor: 80))
        // An MCP server started by the agent
        #expect(AdmitWaits.Scope.caller(of: 104, lineage: Self.tree) == AdmitWaits.Scope(anchor: 80))
        // A person in a terminal tab
        #expect(AdmitWaits.Scope.caller(of: 201, lineage: Self.tree) == AdmitWaits.Scope(anchor: 61))
        // Only shells above it, or nothing at all
        let shells = Self.lineage([5: (1, "sh"), 6: (5, "zsh"), 7: (6, "xq")])
        #expect(AdmitWaits.Scope.caller(of: 7, lineage: shells) == AdmitWaits.Scope(anchor: 5))
        #expect(AdmitWaits.Scope.caller(of: 301, lineage: Self.tree) == AdmitWaits.Scope(anchor: 301))
    }

    @Test func whoseAnItemIs() {
        #expect(me.whose(102, lineage: Self.tree) == .mine)
        #expect(me.whose(104, lineage: Self.tree) == .mine)
        #expect(me.whose(201, lineage: Self.tree) == .others)
        // Its shell exited and launchd took it: nobody can tell
        #expect(me.whose(301, lineage: Self.tree) == .unknown)
        let wrapped = Self.lineage([5: (1, "sh"), 7: (5, "xq")])
        #expect(me.whose(7, lineage: wrapped) == .unknown)
        // A service run by a shell script (a CI runner) has a program above: someone else's
        let service = Self.lineage([5: (1, "bash"), 6: (5, "Runner.Listener"), 8: (6, "bash"), 9: (8, "xq")])
        #expect(me.whose(9, lineage: service) == .others)
        #expect(AdmitWaits.Scope.everyone.whose(201, lineage: Self.tree) == .mine)
        #expect(Self.tree.ancestors(of: 101) == [101, 90, 80, 70])
    }

    @Test func theKernelKnowsThisProcess() {
        let name = ProcTable.kernelName(of: getpid())
        #expect(name?.isEmpty == false)
        #expect(ProcTable.kernelName(of: 0) == nil)
        let up = AdmitWaits.Lineage.kernel.ancestors(of: getpid())
        #expect(up.first == getpid() && up.contains(getppid()))
        let caller = AdmitWaits.Scope.caller(of: getpid())
        #expect(caller.anchor.map { up.contains($0) } == true)
        #expect(caller.whose(getpid(), lineage: .kernel) == .mine)
    }

    // MARK: One look

    @Test func cursorsRoundTrip() {
        let c = AdmitWaits.Cursor(time: Date(timeIntervalSince1970: 1_765_520_000.25), seen: [33, 31])
        #expect(c.text == "1765520000.250;31,33")
        #expect(AdmitWaits.Cursor(c.text) == c)
        #expect(AdmitWaits.Cursor("1765520000;") == AdmitWaits.Cursor(time: Date(timeIntervalSince1970: 1_765_520_000)))
        #expect(AdmitWaits.Cursor(" 1765520000.5;#31, 33 ")?.seen == [31, 33])
        for bad in ["", "31", "x;31", "1765520000;a", "1;2;3", "1;2;x;4;", "1;2;3;x;"] {
            #expect(AdmitWaits.Cursor(bad) == nil, "\(bad)")
        }
        // Where a state is: the last finished job, and the simulators given back last
        var s = State()
        let at = Date(timeIntervalSince1970: 1_765_519_990)
        s.history = [Done(id: 7, label: "a", project: "p", status: 0, started: nil, ended: at),
                     Done(id: 12, label: "b", project: "p", status: 0, started: nil, ended: at)]
        s.simReturned = ["AAAA1111-0000": at, "BBBB1111-0000": at, "CCCC1111-0000": at.addingTimeInterval(-60)]
        let full = AdmitWaits.Cursor(state: s, time: Date(timeIntervalSince1970: 1_765_520_000), seen: [31])
        #expect(full.text == "1765520000.000;31;12;1765519990;AAAA1111,BBBB1111")
        #expect(AdmitWaits.Cursor(full.text) == full)
        #expect(AdmitWaits.Cursor(state: State(), time: at, seen: []).text == "1765519990.000;;0;0;")
        // The caller's items, and whether each ran or waited
        let mine = AdmitWaits.Cursor(state: s, time: Date(timeIntervalSince1970: 1_765_520_000), seen: [31],
                                     mine: [31: .waiting, 30: .running, 33: .waiting])
        #expect(mine.text == "1765520000.000;31;12;1765519990;AAAA1111,BBBB1111;30r,31w,33w")
        #expect(AdmitWaits.Cursor(mine.text) == mine)
        #expect(AdmitWaits.Cursor("1765520000;;0;0;;")?.mine == [:])
        #expect(AdmitWaits.Cursor("1765520000;;0;0;")?.mine == nil)
        for bad in ["1;2;3;4;;x", "1;2;3;4;;12", "1;2;3;4;;w", "1;2;3;4;;1w;"] {
            #expect(AdmitWaits.Cursor(bad) == nil, "\(bad)")
        }
    }

    /// The state keeps times in whole seconds: what ended or was given back in the same second as the read still
    /// counts once, and only once
    @Test func theSameSecondCountsOnce() {
        let now = Date(timeIntervalSince1970: 1_765_520_000.7)
        var s = queue(now: now)
        let read = AdmitWaits.Cursor(state: s, time: now, seen: [2])
        // #1 ends 0.2 s after the read, written as the same whole second
        let second = Date(timeIntervalSince1970: 1_765_520_000)
        s.history.append(Done(id: 1, label: "Widgets tests", project: "Widgets", status: 0, started: second.addingTimeInterval(-60),
                              ended: second))
        s.simReturned["AAAA1111-0000-0000-0000-000000000001"] = second
        let a = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: read, deadlinePassed: false)
        #expect(a.reason == .changed)
        #expect(a.changes.map(\.kind) == ["ended", "returned"])
        // The next call, with the cursor of that answer, does not get them again
        let next = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: a.cursor, deadlinePassed: false)
        #expect(next.reason == nil && next.changes.isEmpty)
        // Another simulator given back in that same second still counts
        s.simReturned["BBBB1111-0000-0000-0000-000000000003"] = second
        let more = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: a.cursor, deadlinePassed: false)
        #expect(more.reason == .changed && more.changes.map(\.text) == ["simulator BBBB1111 was given back"])
        // A cursor whose last finished job has left the history (it keeps 50) goes by its time
        var gone = a.cursor
        gone.lastDone = 99
        gone.time = second.addingTimeInterval(-1)
        #expect(gone.ended(in: s).map(\.id) == [1])
    }

    @Test func aFirstLookAnswersWhatAlreadyWaits() {
        let now = Date()
        let p = picture(queue(now: now), now: now)
        let a = AdmitWaits.look(p, scope: me, lineage: Self.tree, cursor: AdmitWaits.Cursor(time: now), deadlinePassed: false)
        #expect(a.reason == .waits)
        #expect(a.waits.map(\.id) == [2] && a.unknown.isEmpty)
        #expect(a.cursor.seen == [2] && a.cursor.time == now && a.cursor.lastDone == 0)
        // #3 is the caller's too, and waits for the queue
        #expect(a.others.map(\.id) == [3])
        #expect(a.others.first?.why == "#2 MyApp sample build (MyApp) is waiting ahead")
        #expect(a.lines == [
            "Something new waits for an admit.",
            "Waiting for an admit (yours, 1): #2 MyApp sample build (2 min)",
            "Waiting for something else (yours, 1): #3 Sketchbook build: #2 MyApp sample build (MyApp) is waiting ahead",
        ])
        #expect(a.json["reason"] as? String == "waits" && a.json["cursor"] as? String == a.cursor.text)
        // The same picture again, with the cursor: nothing to answer until the deadline
        let again = AdmitWaits.look(p, scope: me, lineage: Self.tree, cursor: a.cursor, deadlinePassed: false)
        #expect(again.reason == nil)
        let late = AdmitWaits.look(p, scope: me, lineage: Self.tree, cursor: a.cursor, deadlinePassed: true)
        #expect(late.reason == .deadline && late.waits.map(\.id) == [2])
        #expect(late.lines.first == "Nothing changed before the deadline.")
    }

    @Test func somethingEndingWhileSomethingWaitsIsAChange() {
        let now = Date()
        let before = now.addingTimeInterval(-10)
        var s = queue(now: now)
        let cursor = AdmitWaits.Cursor(time: before, seen: [2])
        // Another running job ended after the cursor
        var ended = s
        ended.history.append(Done(id: 9, label: "Widgets lint", project: "Widgets", status: 0,
                                  started: now.addingTimeInterval(-185), ended: now.addingTimeInterval(-5)))
        let a = AdmitWaits.look(picture(ended, now: now), scope: me, lineage: Self.tree, cursor: cursor, deadlinePassed: false)
        #expect(a.reason == .changed)
        #expect(a.changes.map(\.text) == ["#9 Widgets lint (Widgets) ended: succeeded after 3 min"])
        // One that ended before the cursor, or one that never ran, is not
        var old = s
        old.history.append(Done(id: 9, label: "x", project: "p", status: 0, started: now.addingTimeInterval(-90),
                                ended: now.addingTimeInterval(-60)))
        old.history.append(Done(id: 10, label: "y", project: "p", status: nil, started: nil, ended: now))
        #expect(AdmitWaits.look(picture(old, now: now), scope: me, lineage: Self.tree, cursor: cursor, deadlinePassed: false).reason == nil)
        // A simulator given back
        var returned = s
        returned.simReturned[Self.iPhone.udid] = now.addingTimeInterval(-1)
        var p = picture(returned, now: now)
        p.sims = [Self.iPhone]
        let r = AdmitWaits.look(p, scope: me, lineage: Self.tree, cursor: cursor, deadlinePassed: false)
        #expect(r.reason == .changed)
        #expect(r.changes.map(\.text) == ["iPhone 17e AAAA1111 was given back, now shut down"])
        // #2 is held: it stopped waiting for an admit, which is answered
        s.decide(2, .init(kind: .hold, reason: "later", by: "test"))
        s.history = ended.history
        let held = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: cursor, deadlinePassed: false)
        #expect(held.reason == .changed)
        #expect(held.changes.map(\.text).contains("#2 no longer waits for an admit: held (test): later"))
        // After that, with nothing of the caller's waiting for an admit, a job ending is nothing to answer
        #expect(AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: AdmitWaits.Cursor(time: before),
                                deadlinePassed: false).reason == nil)
        // Released, it waits for an admit again: new again
        s.decide(2, nil)
        let back = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree,
                                   cursor: AdmitWaits.Cursor(time: now, seen: []), deadlinePassed: false)
        #expect(back.reason == .waits)
    }

    /// An item of the caller's admitted before any look saw it wait for an admit (from the menu, while ps was slow):
    /// what became of it is still answered, from what the cursor knew was the caller's
    @Test func whatBecameOfMyItemsIsAnsweredWithoutSeeingThemWait() {
        let now = Date()
        var s = queue(now: now)
        s.jobs.removeLast()
        // The person's job #4 (xq run 201) waits too
        s.jobs.append(Job(id: 4, label: "Notes build", cwd: "/Users/u/Notes", argv: ["xcodebuild", "build"], wrapperPid: 201,
                          sims: [], created: now))
        // A cursor from a look that did not see #2 wait for an admit
        let first = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree,
                                    cursor: AdmitWaits.Cursor(state: s, time: now, seen: [2]), deadlinePassed: false)
        #expect(first.cursor.mine == [1: .running, 2: .waiting])
        var cursor = first.cursor
        cursor.seen = []
        // #2 is admitted from the menu and starts, and so does the person's #4
        _ = s.decide(2, .init(kind: .admit, reason: nil, by: "menu"))
        Scheduler.start(2, in: &s, sims: [], now: now)
        Scheduler.start(4, in: &s, sims: [], now: now)
        let started = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: cursor, deadlinePassed: false)
        #expect(started.reason == .changed)
        #expect(started.changes.map(\.text) == ["#2 MyApp sample build started (admitted (menu))"])
        #expect(started.lines.first == "Something of yours started, ended or left.")
        #expect(started.cursor.mine == [1: .running, 2: .running])
        // Nothing more: nothing to answer
        #expect(AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: started.cursor,
                                deadlinePassed: false).reason == nil)
        // It ends, with nothing of the caller's waiting for an admit: answered all the same
        Scheduler.finish(2, status: 0, in: &s, now: now.addingTimeInterval(11))
        let ended = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: started.cursor, deadlinePassed: false)
        #expect(ended.reason == .changed)
        #expect(ended.changes.map(\.text) == ["#2 MyApp sample build (MyApp) ended: succeeded after 11 sec"])
        #expect(ended.lines.first == "Something of yours started, ended or left.")
        // The person's #4 ending is not the caller's
        let all = AdmitWaits.Cursor(state: s, time: now, seen: [], mine: [4: .running])
        Scheduler.finish(4, status: 0, in: &s, now: now.addingTimeInterval(12))
        #expect(AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: ended.cursor,
                                deadlinePassed: false).reason == nil)
        // With all, it is
        let everyone = AdmitWaits.look(picture(s, now: now), scope: .everyone, lineage: Self.tree, cursor: all,
                                       deadlinePassed: false)
        #expect(everyone.reason == .changed && everyone.lines.first == "Something started, ended or left.")
        // One of the caller's that leaves the queue without running, and a simulator wait whose loan begins
        var t = queue(now: now)
        t.simWaits = [SimWait(id: 5, udid: Self.iPhone.udid, name: "iPhone 17e", label: "Sketchbook screenshots", waiter: 110,
                              owner: nil, minutes: 60, since: now)]
        let before = AdmitWaits.Cursor(state: t, time: now, seen: [], mine: [2: .waiting, 3: .waiting, 5: .waiting])
        t.record(t.jobs[2], status: nil, at: now)
        t.jobs.removeLast()
        t.simWaits = []
        t.leases = [Lease(udid: Self.iPhone.udid, name: "iPhone 17e", label: "Sketchbook screenshots", id: 5)]
        let moved = AdmitWaits.look(picture(t, now: now), scope: me, lineage: Self.tree, cursor: before, deadlinePassed: false)
        #expect(moved.reason == .waits, "#2 waits for an admit, which was not seen")
        #expect(moved.changes.map(\.text) == ["#3 Sketchbook build left the queue: cancelled",
                                               "#5 Sketchbook screenshots: iPhone 17e is lent to it"])
        #expect(moved.changes.map(\.kind) == ["left", "lent"])
        // A cursor of an older xq (without mine) tells none of this
        var old = before
        old.mine = nil
        #expect(AdmitWaits.look(picture(t, now: now), scope: me, lineage: Self.tree, cursor: old, deadlinePassed: false)
            .changes.filter { ["left", "lent"].contains($0.kind) }.isEmpty)
    }

    @Test func otherPeoplesItemsAndOrphans() {
        let now = Date()
        var s = queue(now: now)
        // The head is a person's job in a terminal
        s.jobs[1].wrapperPid = 201
        let mine = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree,
                                   cursor: AdmitWaits.Cursor(time: now), deadlinePassed: true)
        #expect(mine.reason == .deadline && mine.waits.isEmpty && mine.unknown.isEmpty)
        #expect(mine.others.map(\.id) == [3], "the caller's own job waits behind it")
        #expect(mine.lines.contains("Waiting for an admit (yours, 0): none"))
        let all = AdmitWaits.look(picture(s, now: now), scope: .everyone, lineage: Self.tree,
                                  cursor: AdmitWaits.Cursor(time: now), deadlinePassed: false)
        #expect(all.reason == .waits && all.waits.map(\.id) == [2] && all.all)
        #expect(all.lines.contains("Waiting for an admit (1): #2 MyApp sample build (2 min)"))
        // Its shell exited: listed apart, to every caller
        s.jobs[1].wrapperPid = 301
        let orphan = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree,
                                     cursor: AdmitWaits.Cursor(time: now), deadlinePassed: false)
        #expect(orphan.reason == .waits && orphan.waits.isEmpty && orphan.unknown.map(\.id) == [2])
        #expect(orphan.lines.contains("Waiting for an admit, owner unknown (its shell has exited): #2 MyApp sample build (2 min)"))
        #expect((orphan.json["ownerUnknown"] as? [[String: Any]])?.count == 1)
        // A waiter that has exited leaves nothing to admit
        s.jobs[1].wrapperPid = 999
        let gone = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree,
                                   cursor: AdmitWaits.Cursor(time: now), deadlinePassed: false)
        #expect(gone.reason == nil && gone.waits.isEmpty && gone.unknown.isEmpty)
    }

    @Test func whatBecameOfAnItem() {
        let now = Date()
        var s = queue(now: now)
        let cursor = AdmitWaits.Cursor(time: now.addingTimeInterval(-10), seen: [2, 4, 5, 6, 7, 8])
        Scheduler.start(2, in: &s, sims: [], now: now)
        var w = SimWait(id: 4, udid: Self.iPhone.udid, name: "iPhone 17e", label: "shots", waiter: 110, owner: nil, minutes: 60)
        w.decision = .init(kind: .admit, reason: nil, by: "menu")
        var w2 = w
        w2.id = 7
        w2.decision = nil
        s.simWaits = [w, w2]
        s.leases = [Lease(udid: "BBBB", name: "iPad", label: "shots", id: 5)]
        s.history.append(Done(id: 6, label: "z", project: "p", status: nil, started: nil, ended: now.addingTimeInterval(-20)))
        s.history.append(Done(id: 8, label: "z", project: "p", status: 0, started: now.addingTimeInterval(-60), ended: now.addingTimeInterval(-20)))
        let a = AdmitWaits.look(picture(s, now: now), scope: me, lineage: Self.tree, cursor: cursor, deadlinePassed: true)
        #expect(a.changes.filter { $0.kind == "noLonger" }.map(\.text) == [
            "#2 no longer waits for an admit: running",
            "#4 no longer waits for an admit: admitted (menu)",
            "#5 no longer waits for an admit: iPad is lent to it",
            "#6 no longer waits for an admit: it left the queue",
            "#7 no longer waits for an admit: it waits for iPhone 17e",
            "#8 no longer waits for an admit: it ended",
        ])
        // #3 is now the head: what it waits for
        #expect(AdmitWaits.after(3, in: picture(s, now: now)) == "it waits: waiting for an agent to admit it (xq admit 3, or the MCP tool admit)")
        #expect(AdmitWaits.after(42, in: picture(s, now: now)) == "it is gone")
        var behind = queue(now: now)
        behind.moveToFront(3)
        #expect(AdmitWaits.after(2, in: picture(behind, now: now)) == "it waits for the queue")
    }

    @Test func underAnotherPolicyNothingWaitsForAnAdmit() {
        let now = Date()
        let a = AdmitWaits.look(picture(queue(now: now), config: Config(), now: now), scope: me, lineage: Self.tree,
                                cursor: AdmitWaits.Cursor(time: now), deadlinePassed: false)
        #expect(a.reason == .policy)
        #expect(a.lines == ["The policy is cores, not agent: nothing waits for an admit under it (the policy decides when jobs start)."])
    }

    @Test func remindersComeEveryFewMinutes() {
        var r = AdmitWaits.Reminder()
        let t = Date()
        #expect(r.look(waits: true, id: 3, label: "MyApp", now: t) == nil, "the first line comes from the change itself")
        #expect(r.look(waits: true, id: 3, label: "MyApp", now: t.addingTimeInterval(60)) == nil)
        #expect(r.look(waits: true, id: 3, label: "MyApp", now: t.addingTimeInterval(180))
                == "#3 MyApp: still waits for an admit (for 3 min): xq admit 3, or the MCP tool admit")
        #expect(r.look(waits: true, id: 3, label: "MyApp", now: t.addingTimeInterval(200)) == nil)
        #expect(r.look(waits: true, id: 3, label: "MyApp", now: t.addingTimeInterval(360))?.contains("(for 6 min)") == true)
        // Admitted or held: it starts over
        #expect(r.look(waits: false, id: 3, label: "MyApp", now: t.addingTimeInterval(400)) == nil)
        #expect(r.look(waits: true, id: 3, label: "MyApp", now: t.addingTimeInterval(600)) == nil)
    }

    // MARK: The call

    func scratch(_ config: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-admit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    @Test func theToolAnswersFromTheStateFile() async throws {
        let home = try scratch(#"{"watch": ["no-such-process"], "policy": "agent", "slots": 1}"#)
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            // Nothing waits: the deadline
            let none = await XQMCP.call("wait_for_admit", ["wait": 0])
            #expect(none.isError != true, "\(text(none))")
            #expect(none.structuredContent?.objectValue?["reason"] == "deadline")
            #expect(text(none).contains("Waiting for an admit (yours, 0): none"))
            let bad = await XQMCP.call("wait_for_admit", ["cursor": "yesterday"])
            #expect(bad.isError == true && text(bad).contains("is not one wait_for_admit returned"))

            // #1 runs and #2 waits at the head, both under this test process
            try Store.update { s in
                s.jobs = [Job(id: 1, label: "Widgets tests", cwd: "/Users/u/Widgets", argv: ["sleep", "30"], wrapperPid: getpid(), sims: []),
                          Job(id: 2, label: "MyApp sample build", cwd: "/Users/u/MyApp", argv: ["sleep", "30"], wrapperPid: getpid(), sims: [])]
                s.nextId = 3
                Scheduler.start(1, in: &s, sims: [])
            }
            let first = await XQMCP.call("wait_for_admit", ["wait": 5])
            #expect(first.structuredContent?.objectValue?["reason"] == "waits", "\(text(first))")
            #expect(text(first).contains("Waiting for an admit (yours, 1): #2 MyApp sample build"))
            #expect(text(first).contains("read explain (job: 2) and status"))
            let cursor = try #require(first.structuredContent?.objectValue?["cursor"]?.stringValue)
            // With the cursor, the same picture waits for the deadline
            let start = Date()
            let again = await XQMCP.call("wait_for_admit", ["wait": 2, "cursor": .string(cursor)])
            #expect(again.structuredContent?.objectValue?["reason"] == "deadline", "\(text(again))")
            #expect(Date().timeIntervalSince(start) >= 1.9)
            // The running job ends while #2 still waits (a third keeps the slot busy)
            try Store.update { s in
                var j = Job(id: 3, label: "Sketchbook build", cwd: "/Users/u/Sketchbook", argv: ["sleep", "30"], wrapperPid: getpid(), sims: [])
                j.phase = .running
                j.started = Date()
                s.jobs.append(j)
                Scheduler.finish(1, status: 0, in: &s)
            }
            let changed = await XQMCP.call("wait_for_admit", ["wait": 5, "cursor": .string(cursor), "all": true])
            #expect(changed.structuredContent?.objectValue?["reason"] == "changed", "\(text(changed))")
            #expect(text(changed).contains("Changed: #1 Widgets tests (Widgets) ended: succeeded"))
            #expect(text(changed).contains("Waiting for an admit (1): #2"))
            // #3 ends and #2 starts: nothing waits any more, which is answered at once
            let after = try #require(changed.structuredContent?.objectValue?["cursor"]?.stringValue)
            try Store.update { s in
                Scheduler.finish(3, status: 0, in: &s)
                Scheduler.start(2, in: &s, sims: [])
            }
            let stopped = await XQMCP.call("wait_for_admit", ["wait": 30, "cursor": .string(after), "all": true])
            #expect(stopped.structuredContent?.objectValue?["reason"] == "changed", "\(text(stopped))")
            #expect(text(stopped).hasPrefix("Something stopped waiting for an admit.\nWaiting for an admit (0): none\n"))
            #expect(text(stopped).contains("#2 no longer waits for an admit: running"))

            // Under another policy, it answers at once
            try Data(#"{"watch": ["no-such-process"]}"#.utf8).write(to: home.appendingPathComponent("config.json"))
            let cores = await XQMCP.call("wait_for_admit", ["wait": 600])
            #expect(cores.structuredContent?.objectValue?["reason"] == "policy")
            #expect(text(cores) == "The policy is cores, not agent: nothing waits for an admit under it (the policy decides when jobs start).")
        }
    }

    /// What the cursor saw waiting for an admit stops waiting, and nothing is left waiting: answered at once, as a
    /// change, with what became of each. With the cursor of that answer, nothing is answered until the deadline
    @Test func whatStopsWaitingIsAnswered() {
        let now = Date()
        var s = queue(now: now)
        s.jobs.removeLast()
        var w = SimWait(id: 4, udid: Self.iPhone.udid, name: "iPhone 17e", label: "Sketchbook screenshots", waiter: 110,
                        owner: nil, minutes: 60, since: now.addingTimeInterval(-50))
        w.agentWaitSince = now.addingTimeInterval(-40)
        s.simWaits = [w]
        let before = AdmitWaits.look(picture(s, simSteps: [4: .room(.awaitingAgent(4, nil))], now: now), scope: me,
                                     lineage: Self.tree, cursor: AdmitWaits.Cursor(state: s, time: now, seen: []), deadlinePassed: false)
        #expect(before.reason == .waits && before.cursor.seen == [2, 4])
        // #1 ends, #2 starts within the slots, and #4's boot goes ahead: its loan begins
        Scheduler.finish(1, status: 0, in: &s)
        Scheduler.start(2, in: &s, sims: [], now: now)
        s.simWaits = []
        s.leases = [Lease(udid: Self.iPhone.udid, name: "iPhone 17e", label: "Sketchbook screenshots", id: 4)]
        let p = picture(s, now: now)
        let a = AdmitWaits.look(p, scope: me, lineage: Self.tree, cursor: before.cursor, deadlinePassed: false)
        #expect(a.reason == .changed && a.waits.isEmpty)
        #expect(a.lines.first == "Something stopped waiting for an admit.")
        #expect(a.lines.contains("Waiting for an admit (yours, 0): none"))
        #expect(a.changes.map(\.text) == ["#1 Widgets tests (Widgets) ended: succeeded after 3 min",
                                          "#2 no longer waits for an admit: running",
                                          "#4 no longer waits for an admit: iPhone 17e is lent to it"])
        #expect(a.json["reason"] as? String == "changed")
        // The next call, with that answer's cursor, does not answer at once
        let again = AdmitWaits.look(p, scope: me, lineage: Self.tree, cursor: a.cursor, deadlinePassed: false)
        #expect(again.reason == nil && again.changes.isEmpty)
        #expect(AdmitWaits.look(p, scope: me, lineage: Self.tree, cursor: a.cursor, deadlinePassed: true).reason == .deadline)
    }

    /// ps that never answers (a very busy Mac): the call still ends near its deadline, says that it does not know,
    /// and hands back the cursor it was given
    @Test func aStuckPsDoesNotOverrunTheDeadline() async throws {
        let home = try scratch(#"{"watch": ["no-such-process"], "policy": "agent", "slots": 1}"#)
        defer { try? FileManager.default.removeItem(at: home) }
        var stuck = StatusProbes()
        stuck.processes = {
            try? await Task.sleep(for: .seconds(86_400))
            return ProcTable([])
        }
        try await Store.$home.withValue(home) {
            try Store.update { s in
                s.jobs = [Job(id: 1, label: "Widgets tests", cwd: "/Users/u/Widgets", argv: ["sleep", "30"], wrapperPid: getpid(), sims: []),
                          Job(id: 2, label: "MyApp sample build", cwd: "/Users/u/MyApp", argv: ["sleep", "30"], wrapperPid: getpid(), sims: [])]
                s.nextId = 3
                Scheduler.start(1, in: &s, sims: [])
            }
            let given = AdmitWaits.Cursor(time: Date(), seen: [2], lastDone: 0, returned: (Date(timeIntervalSince1970: 0), []))
            let start = ContinuousClock.now
            let a = await StatusProbes.$current.withValue(stuck) {
                await AdmitWaits.wait(scope: .everyone, cursor: given, until: Date().addingTimeInterval(1))
            }
            #expect(ContinuousClock.now - start < .seconds(10), "not past the deadline by more than the grace")
            #expect(a.reason == .deadline && a.late && a.waits.isEmpty && a.changes.isEmpty)
            #expect(a.cursor == given, "nothing was learned: the next call starts where this one did")
            #expect(a.lines == ["Nothing changed before the deadline.",
                                "Not known what waits for an admit: ps or simctl gave no answer before the deadline."])
            #expect(a.json["late"] as? Bool == true)
            // The MCP tool says the same, and still gives the cursor
            let tool = await StatusProbes.$current.withValue(stuck) { await XQMCP.call("wait_for_admit", ["wait": 1]) }
            #expect(tool.structuredContent?.objectValue?["late"] == true, "\(text(tool))")
            #expect(text(tool).contains("Not known what waits for an admit"))
        }
    }

    /// ps that never answers, with no deadline (xq wait --admit without --timeout): one of the caller's jobs ending
    /// is still answered, from the state file alone
    @Test func aStuckPsStillTellsWhatEnded() async throws {
        let home = try scratch(#"{"watch": ["no-such-process"], "policy": "agent", "slots": 1}"#)
        defer { try? FileManager.default.removeItem(at: home) }
        var stuck = StatusProbes()
        stuck.processes = {
            try? await Task.sleep(for: .seconds(86_400))
            return ProcTable([])
        }
        try await Store.$home.withValue(home) {
            let now = Date()
            try Store.update { s in
                s.jobs = [Job(id: 1, label: "Widgets tests", cwd: "/Users/u/Widgets", argv: ["sleep", "30"], wrapperPid: getpid(), sims: []),
                          Job(id: 2, label: "MyApp sample build", cwd: "/Users/u/MyApp", argv: ["sleep", "30"], wrapperPid: getpid(), sims: []),
                          Job(id: 3, label: "Sketchbook build", cwd: "/Users/u/Sketchbook", argv: ["sleep", "30"], wrapperPid: getpid(), sims: [])]
                s.nextId = 4
                Scheduler.start(1, in: &s, sims: [], now: now.addingTimeInterval(-60))
                // #2 was admitted from the menu, ran and ended
                Scheduler.start(2, in: &s, sims: [], now: now.addingTimeInterval(-11))
                Scheduler.finish(2, status: 0, in: &s, now: now)
            }
            let given = AdmitWaits.Cursor(time: now.addingTimeInterval(-20), seen: [], lastDone: 0,
                                          returned: (Date(timeIntervalSince1970: 0), []), mine: [1: .running, 2: .waiting])
            let start = ContinuousClock.now
            let a = await StatusProbes.$current.withValue(stuck) {
                await AdmitWaits.wait(scope: .everyone, cursor: given, until: nil, lookLimit: .seconds(1))
            }
            #expect(ContinuousClock.now - start < .seconds(10))
            #expect(a.reason == .changed && a.late)
            #expect(a.changes.map(\.text) == ["#2 MyApp sample build (MyApp) ended: succeeded after 11 sec"])
            #expect(a.lines == ["Something started, ended or left.",
                                "Not known what waits for an admit: ps or simctl gave no answer before the deadline.",
                                "Changed: #2 MyApp sample build (MyApp) ended: succeeded after 11 sec"])
            #expect(a.cursor.mine == [1: .running, 3: .waiting] && a.cursor.lastDone == 2)
            // Nothing more to tell: with a deadline, the call ends there, saying that it does not know
            let b = await StatusProbes.$current.withValue(stuck) {
                await AdmitWaits.wait(scope: .everyone, cursor: a.cursor, until: Date().addingTimeInterval(2), lookLimit: .seconds(1))
            }
            #expect(b.reason == .deadline && b.late && b.changes.isEmpty && b.cursor == a.cursor)
        }
    }

    @Test func theCallLooksAgainOnlyWhenTheQueueChanged() {
        var s = queue(now: Date())
        let k = AdmitWaits.key(s)
        s.jobs[0].usage = Usage()
        s.jobs[0].childPid = 42
        s.simIdleSince = ["x": Date()]
        #expect(AdmitWaits.key(s) == k, "a running job's measurements are not a change")
        s.decide(2, .init(kind: .hold, reason: "x", by: "test"))
        #expect(AdmitWaits.key(s) != k)
    }
}
