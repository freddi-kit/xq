import Foundation
import MCP
import Testing
@testable import XQCore

/// Borrowing a simulator without a job (xq sim take, the MCP tools sim_take and sim_give): each simulator has its
/// own line, a wait keeps its place and its number, and only the holder gives it back
@Suite(.serialized) struct SimLineTests {
    let sim = Sim(udid: "S1-UDID", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: true)

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-sims-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"], "rampSeconds": 0}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// Waiters 500 and 600 are alive; config watches nothing on this Mac
    var procs: ProcTable { ProcTable([Proc(pid: 500, ppid: 1, args: "xq sim take"), Proc(pid: 600, ppid: 1, args: "xq sim take")]) }
    var config: Config { var c = Config(); c.watch = ["no-such-process"]; return c }

    /// First come, first served: the second wait gets the simulator only after the first gives it back, and keeps
    /// its number on the lease
    @Test func waitsAreServedInOrder() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let now = Date()
            let a = try Lending.enqueue(sim, label: "A", minutes: 10, owner: nil, waiter: 500, now: now)
            let b = try Lending.enqueue(sim, label: "B", minutes: 10, owner: 600, waiter: 600, now: now.addingTimeInterval(1))
            #expect(Lending.place(of: b, in: Store.readState()) == (2, 2))
            // B may not overtake A, even though the simulator is free
            #expect(try Lending.step(b.id, procs: procs, config: config, sims: [sim], now: now) == .waiting("#\(a.id) A waits for it first"))
            guard case .lent(let l) = try Lending.step(a.id, procs: procs, config: config, sims: [sim], now: now) else {
                Issue.record("A was not lent the simulator")
                return
            }
            #expect(l.id == a.id && l.label == "A" && l.until == now.addingTimeInterval(600))
            guard case .lent(let again) = try Lending.step(a.id, procs: procs, config: config, sims: [sim], now: now) else {
                Issue.record("asking again does not return the lease")
                return
            }
            #expect(again.id == a.id && again.udid == sim.udid)
            #expect(try Lending.step(b.id, procs: procs, config: config, sims: [sim], now: now) == .waiting("lent to #\(a.id) A"))
            #expect(Store.readState().simWaits.map(\.id) == [b.id])

            _ = try Control.giveSim("iPhone 17e", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test")
            guard case .lent(let lb) = try Lending.step(b.id, procs: procs, config: config, sims: [sim], now: now) else {
                Issue.record("B was not lent the simulator")
                return
            }
            #expect(lb.ownerPid == 600 && lb.id == b.id)
            #expect(Store.readState().simWaits.isEmpty)
            // Withdrawn or returned: gone
            _ = try Control.giveSim("iPhone 17e", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test")
            #expect(try Lending.step(b.id, procs: procs, config: config, sims: [sim], now: now) == .gone)
        }
    }

    /// Between jobs and waits, who came first (the lower number) goes first: an earlier job that needs the simulator holds a wait back,
    /// and an earlier wait holds back a job (Blocker.simWaited)
    @Test func jobsAndWaitsTakeTurns() throws {
        let now = Date()
        let roomy = { Resources(cores: 10, load1: 0, availableGB: 30, totalGB: 64, thermal: 0) }
        var s = State()
        var job = Job(id: 1, label: "MyApp tests", cwd: "/w/MyApp", argv: ["xcodebuild", "test"], wrapperPid: 500,
                      sims: [sim.udid], created: now)
        s.jobs = [job]
        let later = SimWait(id: 2, udid: sim.udid, name: sim.name, label: "by hand", waiter: 600, owner: nil, minutes: 5,
                            since: now.addingTimeInterval(1))
        s.simWaits = [later]
        // The job would start if it had the simulator: it goes first
        #expect(Scheduler.simWaitBlocker(later, state: s, procs: procs, config: config, sims: [sim], resources: roomy)?.contains("#1 MyApp tests") == true)
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: config, resources: roomy) == nil)
        #expect(Lending.place(of: later, in: s) == (1, 1))
        // Held (or waiting for a slot, or an admit): it waits anyway, so the free simulator is lent
        s.jobs[0].decision = Job.Decision(kind: .hold, reason: "later", by: "test")
        #expect(Scheduler.simWaitBlocker(later, state: s, procs: procs, config: config, sims: [sim], resources: roomy) == nil)

        // A job that came after the wait (a higher number) waits for it
        job.id = 3
        s.jobs = [job]
        #expect(Scheduler.blocker(for: 3, state: s, procs: procs, config: config) == .simWaited(later))
        #expect(Scheduler.simWaitBlocker(later, state: s, procs: procs, config: config, sims: [sim], resources: roomy) == nil)
    }

    /// Giving back: a short bare number is never taken for the start of a UDID; a name withdraws your own wait;
    /// giving up a wait that was just lent frees the simulator, and its waiter is told it was given up
    @Test func givingBackIsExact() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let seven = Sim(udid: "7ABC0000-0000-0000-0000-000000000000", name: "iPad Air", runtime: sim.runtime, booted: true)
            try Store.update { s in s.leases = [Lease(udid: seven.udid, name: seven.name, label: "someone")] }
            #expect(throws: Control.GiveRefusal.notBorrowed("7")) {
                try Control.giveSim("7", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test")
            }
            #expect(Store.readState().leases.count == 1, "loan #7 has ended; another loan whose UDID starts with 7 stays")

            // By name: your own wait for it is withdrawn, someone else's loan stays
            try Store.update { s in s.leases = [Lease(udid: sim.udid, name: sim.name, label: "an agent", ownerPid: 600, id: 1, agent: true)] }
            let w = try Lending.enqueue(sim, label: "mine", minutes: 5, owner: nil, waiter: 500)
            guard case .withdrew(let gone) = try Control.giveSim(sim.name, force: false, mine: { $0.ownerPid == 500 },
                                                                 mineWait: { $0.waiter == 500 }, by: "test") else {
                Issue.record("own wait not withdrawn by name")
                return
            }
            #expect(gone.id == w.id && Store.readState().leases.count == 1 && Lending.wasWithdrawn(w.id))

            // Given up just after it was lent: the loan goes too
            try Store.update { s in s.leases = [] }
            let x = try Lending.enqueue(sim, label: "x", minutes: 5, owner: nil, waiter: 500)
            _ = try Lending.step(x.id, procs: procs, config: config, sims: [sim])
            #expect(Store.readState().leases.map(\.id) == [x.id])
            #expect(try Lending.cancel(x.id, by: "test")?.id == x.id)
            #expect(Store.readState().leases.isEmpty && Lending.wasWithdrawn(x.id))
        }
    }

    /// A wait whose waiter exited is dropped; the other is kept
    @Test func tidyDropsWaitsOfWaitersThatExited() {
        let now = Date()
        var s = State()
        s.simWaits = [SimWait(id: 1, udid: sim.udid, name: sim.name, label: "gone", waiter: 700, owner: nil, minutes: 5, since: now),
                      SimWait(id: 2, udid: sim.udid, name: sim.name, label: "here", waiter: 500, owner: nil, minutes: 5, since: now)]
        Scheduler.tidy(&s, procs: ProcTable(procs.procs, taken: now.addingTimeInterval(1)), now: now)
        #expect(s.simWaits.map(\.id) == [2])
        // Nothing is dropped when ps failed
        s.simWaits.append(SimWait(id: 3, udid: sim.udid, name: sim.name, label: "x", waiter: 700, owner: nil, minutes: 5, since: now))
        Scheduler.tidy(&s, procs: ProcTable([]), now: now)
        #expect(s.simWaits.count == 2)
    }

    /// Only the holder gives a simulator back: someone else's needs force
    @Test func onlyTheHolderGivesItBack() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            try Store.update { s in s.leases = [Lease(udid: sim.udid, name: sim.name, label: "an agent", ownerPid: 600, id: 4, agent: true)] }
            let other = { (l: Lease) in l.ownerPid == 500 }, holder = { (l: Lease) in l.ownerPid == 600 }
            #expect(throws: Control.GiveRefusal.someoneElse("iPhone 17e is lent to #4 an agent")) {
                try Control.giveSim(sim.name, force: false, mine: other, mineWait: { _ in false }, by: "test")
            }
            #expect(Store.readState().leases.count == 1)
            // By number, as xq sim take printed it
            guard case .returned(let ls) = try Control.giveSim("#4", force: false, mine: holder, mineWait: { _ in false }, by: "test") else {
                Issue.record("not returned")
                return
            }
            #expect(ls.map(\.id) == [4])
            // A job's loan, and someone else's, only with force
            try Store.update { s in s.leases = [Lease(udid: sim.udid, name: sim.name, label: "#7 MyApp tests", jobId: 7)] }
            #expect(throws: Control.GiveRefusal.self) { try Control.giveSim(sim.udid, force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test") }
            try Store.update { s in s.leases = [Lease(udid: sim.udid, name: sim.name, label: "x", ownerPid: 600)] }
            guard case .returned(let forced) = try Control.giveSim("S1-UDID", force: true, mine: { _ in false }, mineWait: { _ in false }, by: "test") else {
                Issue.record("not returned with force")
                return
            }
            #expect(forced.count == 1)
            // A wait by number: only its own, unless forced
            let w = try Lending.enqueue(sim, label: "B", minutes: 5, owner: nil, waiter: 600)
            #expect(throws: Control.GiveRefusal.self) { try Control.giveSim("#\(w.id)", force: false, mine: { _ in true }, mineWait: { _ in false }, by: "test") }
            guard case .withdrew(let gone) = try Control.giveSim("\(w.id)", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test") else {
                Issue.record("not withdrawn")
                return
            }
            #expect(gone.id == w.id && Store.readState().simWaits.isEmpty)
        }
    }

    /// state.json from before simWaits, and leases without a number
    @Test func readsStateWithoutTheNewFields() throws {
        let old = #"{"nextId":3,"jobs":[],"leases":[{"udid":"U","name":"n","label":"l","since":"2026-12-09T00:00:00Z"}],"history":[]}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let s = try d.decode(State.self, from: Data(old.utf8))
        #expect(s.simWaits.isEmpty && s.leases.first?.id == nil && s.leases.first?.agent == false)
        var t = s
        t.simWaits = [SimWait(id: 3, udid: "U", name: "n", label: "w", waiter: 5, owner: 6, minutes: 7,
                              since: Date(timeIntervalSince1970: 1_800_000_000), agent: true)]
        t.leases[0].id = 2
        t.leases[0].agent = true
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        #expect(try d.decode(State.self, from: try e.encode(t)) == t)
    }

    /// The MCP tools: sim_take gets in line and keeps the place, refuses a second wait with the default label, and
    /// sim_give stops waiting by number. Uses a simulator of this Mac but never boots it: someone else holds it
    @Test func mcpSimTakeKeepsAPlace() async throws {
        guard let real = await Sims.list().first else { return }
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { s in
                s.leases = [Lease(udid: real.udid, name: real.name, label: "someone else", until: Date().addingTimeInterval(600))]
            }
            let first = await XQMCP.call("sim_take", ["simulator": .string(real.udid), "wait": 0])
            #expect(first.isError != true, "\(text(first))")
            let id = Store.readState().simWaits.first?.id ?? 0
            #expect(text(first).hasPrefix("#\(id) an agent (MCP) in") && text(first).contains("place 1 of 1")
                    && text(first).contains("lent to someone else") && text(first).contains("sim_take with job: \(id)"), "\(text(first))")
            let again = await XQMCP.call("sim_take", ["job": .int(id), "wait": 0])
            #expect(text(again).hasPrefix("#\(id) "), "\(text(again))")
            let dup = await XQMCP.call("sim_take", ["simulator": .string(real.udid), "wait": 0])
            #expect(dup.isError == true && text(dup).contains("job: \(id)"), "\(text(dup))")
            #expect(Store.readState().simWaits.count == 1)
            #expect(await XQMCP.call("sim_give", ["job": 999]).isError == true)
            // By the simulator, sim_give withdraws the agent's own wait, not someone else's loan
            let withdrew = await XQMCP.call("sim_give", ["simulator": .string(real.udid)])
            #expect(text(withdrew).hasPrefix("withdrew #\(id) an agent (MCP) in ") && text(withdrew).hasSuffix("(waiting for \(real.name))"), "\(text(withdrew))")
            #expect(Store.readState().simWaits.isEmpty)
            // With no wait of its own left, someone else's simulator is not returned
            #expect(await XQMCP.call("sim_give", ["simulator": .string(real.udid)]).isError == true)
            // Its own wait, already withdrawn: not an error, it says so
            let gone = await XQMCP.call("sim_give", ["job": .int(id)])
            #expect(gone.isError != true && text(gone).contains("was already withdrawn at ")
                    && text(gone).contains("before it was lent: given up (MCP)"), "\(text(gone))")
            #expect(Store.readState().leases.count == 1)
        }
    }

    /// Between calls, the server lends a waiting agent its simulator once it is free; the next sim_take with the
    /// number gets it, and sim_give with the number returns it. A made-up simulator, so nothing is booted
    @Test func mcpServerLendsBetweenCalls() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { s in s.leases = [Lease(udid: sim.udid, name: sim.name, label: "someone else")] }
            let w = try Lending.enqueue(sim, label: "A shots", minutes: 5, owner: Turn.agentOwner, waiter: getpid(), agent: true)
            await XQMCP.moveSimWaitsOnce()
            #expect(Store.readState().simWaits.map(\.id) == [w.id], "still lent to someone else")
            try Store.update { s in s.leases = [] }
            await XQMCP.moveSimWaitsOnce()
            #expect(Store.readState().leases.map(\.id) == [w.id] && Store.readState().simWaits.isEmpty)

            let got = await XQMCP.call("sim_take", ["job": .int(w.id), "wait": 0])
            #expect(text(got).hasPrefix("You already have iPhone 17e: S1-UDID") && text(got).contains("sim_give with job: \(w.id)"), "\(text(got))")
            let given = await XQMCP.call("sim_give", ["job": .int(w.id)])
            #expect(text(given) == "returned iPhone 17e (#\(w.id) A shots)", "\(text(given))")
            #expect(Store.readState().leases.isEmpty)
        }
    }
}

/// Booting a shut-down simulator for a loan needs room, as one more job does: beyond slots the policy decides (an
/// agent's admit, a script, or the built-in rule with a simulator's estimate), and an admit skips the check
@Suite(.serialized) struct BootRoomTests {
    let off = Sim(udid: "S1-UDID", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false)
    var on: Sim { var s = off; s.booted = true; return s }
    let roomy = { Resources(cores: 10, load1: 0, availableGB: 30, totalGB: 64, thermal: 0) }
    let full = { Resources(cores: 10, load1: 0, availableGB: 5, totalGB: 64, thermal: 0) }
    /// Waiters 500 (a running job's xq run) and 600 (xq sim take) are alive
    var procs: ProcTable { ProcTable([Proc(pid: 500, ppid: 1, args: "xq run"), Proc(pid: 600, ppid: 1, args: "xq sim take")]) }

    func config(_ policy: String? = nil) -> Config {
        var c = Config()
        c.watch = ["no-such-process"]
        c.rampSeconds = 0
        c.policy = policy
        return c
    }

    /// One job running for 10 minutes (it fills slots 1), and a wait for the simulator
    func busy(_ now: Date) -> (State, SimWait) {
        var s = State()
        var job = Job(id: 1, label: "MyApp build", cwd: "/w/MyApp", argv: ["xcodebuild"], wrapperPid: 500, sims: [],
                      created: now.addingTimeInterval(-600))
        job.phase = .running
        job.started = now.addingTimeInterval(-600)
        s.jobs = [job]
        let w = SimWait(id: 2, udid: off.udid, name: off.name, label: "shots", waiter: 600, owner: nil, minutes: 5, since: now)
        s.simWaits = [w]
        s.nextId = 3
        return (s, w)
    }

    @Test func onlyABootBeyondSlotsAsks() {
        let now = Date()
        var (s, w) = busy(now)
        let agent = config("agent")
        #expect(Lending.blocker(w, state: s, procs: procs, config: agent, sims: [off], resources: roomy, now: now)
                == .room(.awaitingAgent(2, nil)))
        // A booted simulator, or one not to be booted (--no-boot), is lent without asking
        #expect(Lending.blocker(w, state: s, procs: procs, config: agent, sims: [on], resources: roomy, now: now) == nil)
        var noBoot = w
        noBoot.boots = false
        #expect(Lending.blocker(noBoot, state: s, procs: procs, config: agent, sims: [off], resources: roomy, now: now) == nil)
        // Within slots it always may, as a job does
        var two = agent
        two.slots = 2
        #expect(Lending.blocker(w, state: s, procs: procs, config: two, sims: [off], resources: roomy, now: now) == nil)
        // An admit skips the check
        s.simWaits[0].decision = Job.Decision(kind: .admit, reason: nil, by: "test")
        #expect(Lending.blocker(s.simWaits[0], state: s, procs: procs, config: agent, sims: [off], resources: roomy, now: now) == nil)
        // With agentTimeoutSeconds, the cores rule decides once the time has passed
        var timed = agent
        timed.agentTimeoutSeconds = 60
        var since = w
        since.agentWaitSince = now.addingTimeInterval(-20)
        #expect(Lending.blocker(since, state: s, procs: procs, config: timed, sims: [off], resources: roomy, now: now)
                == .room(.awaitingAgent(2, 40)))
        since.agentWaitSince = now.addingTimeInterval(-61)
        #expect(Lending.blocker(since, state: s, procs: procs, config: timed, sims: [off], resources: roomy, now: now) == nil)
    }

    @Test func theBuiltInRuleLooksAtTheMachine() {
        let now = Date()
        var (s, w) = busy(now)
        let cores = config()
        #expect(Lending.blocker(w, state: s, procs: procs, config: cores, sims: [off], resources: roomy, now: now) == nil)
        guard case .room(.resources(let why))? = Lending.blocker(w, state: s, procs: procs, config: cores, sims: [off],
                                                                 resources: full, now: now) else {
            Issue.record("a boot with too little free memory should wait")
            return
        }
        #expect(why.contains("not enough free memory"), "\(why)")
        // The simulator booted for the last loan has not ramped up yet
        var ramp = cores
        ramp.rampSeconds = 90
        s.leases = [Lease(udid: "OTHER", name: "iPad", label: "earlier", since: now.addingTimeInterval(-30), id: 9, boot: true)]
        #expect(Lending.blocker(w, state: s, procs: procs, config: ramp, sims: [off], resources: roomy, now: now) == .room(.ramp(60)))
        // A script's answer wins over the built-in rule
        #expect(Lending.blocker(w, state: s, procs: procs, config: config("mine.js"), sims: [off], resources: roomy,
                                policy: Policy.Decision(allow: false, reason: "not now"), now: now) == .room(.policy("not now")))
        // Its ctx names the wait as a simulator
        let ctx = Policy.context(boot: w, state: s, procs: procs, config: cores, resources: roomy(), builtin: nil, now: now)
        let job = ctx["job"] as? [String: Any]
        #expect(job?["kind"] as? String == "simulator" && job?["id"] as? Int == 2 && job?["simulator"] as? String == off.name)
    }

    /// Through the state: the wait remembers when it began to wait for an agent, an admit lets it boot, and the lease
    /// says it was lent to boot the simulator
    @Test func anAdmitLetsItBoot() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-boot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let now = Date()
            let (busy, w) = busy(now)
            try Store.update { s in s = busy }
            let agent = config("agent")
            #expect(try Lending.step(w.id, procs: procs, config: agent, sims: [off], resources: roomy, now: now)
                    == .room(.awaitingAgent(2, nil)))
            #expect(Store.readState().simWaits.first?.agentWaitSince.map { abs($0.timeIntervalSince(now)) < 1 } == true)
            try Control.admitSim(w.id, reason: "screenshots first", by: "test")
            guard case .lent(let l) = try Lending.step(w.id, procs: procs, config: agent, sims: [off], resources: roomy, now: now) else {
                Issue.record("an admitted wait should be lent")
                return
            }
            #expect(l.boot && l.id == w.id)
            // Not while the simulator is lent: the admit would not make it go first
            let later = try Lending.enqueue(off, label: "later", minutes: 5, owner: nil, waiter: 600)
            #expect(throws: XQError.self) { try Control.admitSim(later.id, reason: nil, by: "test") }
        }
    }
}

extension BootRoomTests {
    /// maxBootedSimulators: beyond it, a boot for a loan waits even within slots. Every booted simulator counts, and so
    /// does one lent to boot that is still booting; a booted one is still lent, and an admit skips the limit
    @Test func atMostMaxBootedSimulators() {
        let now = Date()
        var s = State()
        let w = SimWait(id: 2, udid: off.udid, name: off.name, label: "shots", waiter: 600, owner: nil, minutes: 5, since: now)
        s.simWaits = [w]
        let a = Sim(udid: "A", name: "iPhone A", runtime: off.runtime, booted: true)
        let b = Sim(udid: "B", name: "iPhone B", runtime: off.runtime, booted: true)
        let c = Sim(udid: "C", name: "iPhone C", runtime: off.runtime, booted: false)
        var cfg = config()
        cfg.maxBootedSimulators = 2
        #expect(Lending.blocker(w, state: s, procs: procs, config: cfg, sims: [off, a, b, c], resources: roomy, now: now)
                == .room(.booted(2, 2)))
        #expect(Scheduler.Blocker.booted(2, 2).text == "2 of at most 2 simulators are booted (maxBootedSimulators)")
        cfg.maxBootedSimulators = 3
        #expect(Lending.blocker(w, state: s, procs: procs, config: cfg, sims: [off, a, b, c], resources: roomy, now: now) == nil)
        // C was just lent to boot and is still booting: it counts
        s.leases = [Lease(udid: c.udid, name: c.name, label: "earlier", since: now, id: 1, boot: true)]
        #expect(Lending.blocker(w, state: s, procs: procs, config: cfg, sims: [off, a, b, c], resources: roomy, now: now)
                == .room(.booted(3, 3)))
        // A booted simulator is lent anyway, and an admit skips the limit
        #expect(Lending.blocker(w, state: s, procs: procs, config: cfg, sims: [on, a, b, c], resources: roomy, now: now) == nil)
        var admitted = w
        admitted.decision = Job.Decision(kind: .admit, reason: nil, by: "test")
        #expect(Lending.blocker(admitted, state: s, procs: procs, config: cfg, sims: [off, a, b, c], resources: roomy, now: now) == nil)
        // Zero or negative: no limit
        let zero = try? JSONDecoder().decode(Config.self, from: Data(#"{"maxBootedSimulators": 0}"#.utf8))
        #expect(zero?.maxBootedSimulators == nil)
    }
}

extension BootRoomTests {
    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// sim_limit: anyone may read the limit; an agent may change it only under the agent policy, and the person
    /// changes it in the menu (Control.setMaxBootedSimulators)
    @Test func agentsChangeTheLimitOnlyUnderTheAgentPolicy() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-limit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Data(#"{"watch": ["no-such-process"]}"#.utf8).write(to: home.appendingPathComponent("config.json"))
            let read = await XQMCP.call("sim_limit", [:])
            #expect(read.isError != true && text(read).hasPrefix("no limit on booted simulators"), "\(text(read))")
            let refused = await XQMCP.call("sim_limit", ["max": 3])
            #expect(refused.isError == true && text(refused).contains("only under the agent policy"), "\(text(refused))")
            #expect(Store.config().maxBootedSimulators == nil)

            try Policy.use("agent")
            let set = await XQMCP.call("sim_limit", ["max": 3])
            #expect(set.isError != true && text(set).hasPrefix("at most 3 simulators booted"), "\(text(set))")
            #expect(Store.config().maxBootedSimulators == 3 && Store.config().watch == ["no-such-process"])
            #expect(await XQMCP.call("sim_limit", ["max": -1]).isError == true)
            _ = await XQMCP.call("sim_limit", ["max": 0])
            #expect(Store.config().maxBootedSimulators == nil)

            // The person, from the menu
            try Control.setMaxBootedSimulators(4, by: "menu")
            #expect(Store.config().maxBootedSimulators == 4)
        }
    }
}
