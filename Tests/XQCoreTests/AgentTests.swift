import Foundation
import MCP
import Testing
@testable import XQCore

/// Admit, hold and the agent policy in the queue rules
@Suite struct AdmitHoldTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)
    static let hot = Resources(cores: 10, load1: 500, availableGB: 1, totalGB: 64, thermal: 3)

    var config: Config {
        var c = Config()
        c.jobCores = 4
        c.jobGB = 6
        c.reserveGB = 4
        c.rampSeconds = 0
        return c
    }

    /// Job 1 runs (since `started`), job 2 waits in another folder, job 3 waits behind it
    func state(started: Date) -> (State, ProcTable) {
        var s = State()
        s.jobs = ["a", "b", "c"].enumerated().map { i, p in
            Job(id: i + 1, label: p, cwd: "/w/\(p)", argv: ["xcodebuild"], wrapperPid: Int32(100 + i), sims: [])
        }
        Scheduler.start(1, in: &s, sims: [], now: started)
        return (s, ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") }))
    }

    func admit(_ s: inout State, _ id: Int) { s.decide(id, .init(kind: .admit, reason: "go", by: "test")) }

    /// Below slots the next job starts at once, whatever the policy: the menu must not say it waits
    @Test func roomWhileSlotsAreFree() async {
        var c = config
        c.policy = "agent"
        let idle = await Snapshot.make(state: State(), config: c, procs: ProcTable([]), sims: [], resources: Self.roomy)
        #expect(idle.room.fits)
        #expect(idle.roomText.hasPrefix("room for one more"))
        let (s, procs) = state(started: Date().addingTimeInterval(-10))
        let busy = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy)
        #expect(busy.occupied == 1)
        #expect(!busy.room.fits, "beyond slots the agent policy waits for an admit")
    }

    @Test func admitSkipsOnlyTheRoomCheck() {
        let now = Date()
        var (s, procs) = state(started: now.addingTimeInterval(-10))
        guard case .resources? = Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.hot }, now: now) else {
            Issue.record("a hot Mac had room"); return
        }
        admit(&s, 2)
        #expect(s.jobs[1].admitted)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.hot }, now: now) == nil)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.hot },
                                  policy: .init(allow: false, reason: "script says no"), now: now) == nil, "an admit wins over a script")
        var maxed = config
        maxed.maxSlots = 1
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: maxed, resources: { Self.hot }, now: now) == nil, "and over maxSlots")

        // Queue order still applies
        admit(&s, 3)
        #expect(Scheduler.blocker(for: 3, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) == .ahead(s.jobs[1]))
        // The same DerivedData still applies
        var same = s
        same.jobs[1].cwd = "/w/a"
        #expect(Scheduler.blocker(for: 2, state: same, procs: procs, config: config, resources: { Self.roomy }, now: now)
                == .sameProject(same.jobs[0]))
        // Simulator leases still apply
        var leased = s
        leased.jobs[1].sims = ["S1"]
        leased.leases.append(Lease(udid: "S1", name: "17e", label: "by hand"))
        guard case .simLeased? = Scheduler.blocker(for: 2, state: leased, procs: procs, config: config, resources: { Self.roomy }, now: now) else {
            Issue.record("an admit let a job use a leased simulator"); return
        }
        // --solo still applies
        var solo = s
        solo.jobs[1].solo = true
        guard case .full? = Scheduler.blocker(for: 2, state: solo, procs: procs, config: config, resources: { Self.roomy }, now: now) else {
            Issue.record("an admitted solo job started alongside another"); return
        }
    }

    @Test func holdKeepsAJobWaitingEvenWithAFreeSlot() {
        let now = Date()
        var s = State()
        s.jobs = [Job(id: 1, label: "a", cwd: "/w/a", argv: ["x"], wrapperPid: 100, sims: []),
                  Job(id: 2, label: "b", cwd: "/w/b", argv: ["x"], wrapperPid: 101, sims: [])]
        let procs = ProcTable([Proc(pid: 100, ppid: 1, args: "xq run"), Proc(pid: 101, ppid: 1, args: "xq run")])
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) == nil)
        let hold = Job.Decision(kind: .hold, reason: "after lunch", by: "test")
        let decided = s.decide(1, hold)
        #expect(decided)
        let b = Scheduler.blocker(for: 1, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now)
        #expect(b == .held(1, hold))
        #expect(b?.text == "held (test): after lunch (until xq admit 1 or xq release 1)")
        #expect(b?.waitsForRoom(s.jobs[0]) == false)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) == .ahead(s.jobs[0]),
                "the jobs behind it wait too")
        // An admit replaces the hold; a release clears it
        admit(&s, 1)
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) == nil)
        let both = s.decide(1, hold) && s.decide(1, nil)
        #expect(both)
        #expect(s.jobs[0].decision == nil)
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) == nil)
        // Only waiting jobs can be decided
        Scheduler.start(1, in: &s, sims: [], now: now)
        let running = s.decide(1, hold), missing = s.decide(99, hold)
        #expect(!running && !missing)
    }

    @Test func agentPolicyWaitsForAnAdmitBeyondSlots() {
        let now = Date()
        var c = config
        c.policy = "agent"
        var (s, procs) = state(started: now.addingTimeInterval(-300))
        #expect(Policy.byAgent(c) && Policy.url(c) == nil && !Policy.isCustom(c))
        let b = Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now)
        #expect(b == .awaitingAgent(2, nil), "a roomy Mac still waits for the agent")
        #expect(b?.text == "waiting for an agent to admit it (xq admit 2, or the MCP tool admit)")
        #expect(b?.waitsForRoom(s.jobs[1]) == true)
        admit(&s, 2)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.hot }, now: now) == nil)

        // Within slots, jobs start without an agent
        var empty = State()
        empty.jobs = [Job(id: 1, label: "a", cwd: "/w/a", argv: ["x"], wrapperPid: 100, sims: [])]
        #expect(Scheduler.blocker(for: 1, state: empty, procs: procs, config: c, resources: { Self.hot }, now: now) == nil)
    }

    @Test func agentTimeoutFallsBackToTheCoresRule() {
        let now = Date()
        var c = config
        c.policy = "agent"
        c.agentTimeoutSeconds = 60
        var (s, procs) = state(started: now.addingTimeInterval(-300))
        let first = Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now)
        #expect(first == .awaitingAgent(2, 60), "the clock starts when it first waits for the agent")
        #expect(first?.text.hasSuffix(", or the built-in rule decides in 1 min") == true)
        Scheduler.note(first, for: 2, in: &s, now: now.addingTimeInterval(-45))
        #expect(s.jobs[1].agentWaitSince == now.addingTimeInterval(-45))
        Scheduler.note(first, for: 2, in: &s, now: now)
        #expect(s.jobs[1].agentWaitSince == now.addingTimeInterval(-45), "only the first wait counts")
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now) == .awaitingAgent(2, 15))

        let later = now.addingTimeInterval(20)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, now: later) == nil,
                "after the timeout, the cores rule lets it in on a roomy Mac")
        guard case .resources? = Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.hot }, now: later) else {
            Issue.record("after the timeout, the cores rule did not decide"); return
        }
        // A release restarts the clock
        s.decide(2, .init(kind: .hold, reason: "x", by: "test"))
        s.decide(2, nil)
        #expect(s.jobs[1].agentWaitSince == nil)
        // Other blockers are not noted
        Scheduler.note(.ramp(3), for: 3, in: &s, now: now)
        #expect(s.jobs[2].agentWaitSince == nil)
    }

    @Test func theBuiltinRuleIgnoresAdmitHoldAndTheAgent() {
        let now = Date()
        var c = config
        c.policy = "agent"
        var (s, procs) = state(started: now.addingTimeInterval(-300))
        s.decide(2, .init(kind: .hold, reason: "x", by: "test"))
        #expect(Scheduler.builtinRule(for: s.jobs[1], state: s, procs: procs, config: c, resources: Self.roomy, now: now) == nil)
        guard case .resources? = Scheduler.builtinRule(for: s.jobs[1], state: s, procs: procs, config: c, resources: Self.hot, now: now) else {
            Issue.record("the built-in rule did not look at the machine"); return
        }
    }

    @Test func statusShowsWhyTheHeadWaitsAndDecisions() async {
        let now = Date()
        var c = config
        c.policy = "agent"
        var (s, procs) = state(started: now.addingTimeInterval(-300))
        s.decide(3, .init(kind: .hold, reason: "later", by: "MCP"))
        let snap = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy, now: now)
        #expect(snap.headBlocker == .awaitingAgent(2, nil))
        let report = Format.report(snap)
        #expect(report.contains("policy: agent (an agent or a person admits each job, and each simulator to boot for a loan, beyond slots 1)"))
        #expect(report.contains("why: waiting for an agent to admit it (xq admit 2, or the MCP tool admit)"))
        #expect(report.contains("held (MCP): later"))
        #expect(!snap.room.fits)
    }
}

/// state.json and config.json from older versions, and the new fields
@Suite struct AgentStateTests {
    @Test func readsStateWithoutTheNewFields() throws {
        let old = #"{"nextId":3,"jobs":[{"id":2,"label":"a","cwd":"/w/p","argv":["x"],"wrapperPid":5,"phase":"waiting","sims":[],"created":"2026-12-09T00:00:00Z"}],"leases":[],"history":[]}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let s = try d.decode(State.self, from: Data(old.utf8))
        #expect(s.jobs.first?.decision == nil && s.jobs.first?.agentWaitSince == nil)
    }

    @Test func decisionsSurviveTheStateFile() throws {
        var s = State()
        s.jobs = [Job(id: 1, label: "a", cwd: "/w/a", argv: ["x"], wrapperPid: 5, sims: [], created: Date(timeIntervalSince1970: 1_000))]
        s.decide(1, .init(kind: .hold, reason: "after #3", by: "MCP", at: Date(timeIntervalSince1970: 2_000)))
        s.jobs[0].agentWaitSince = Date(timeIntervalSince1970: 1_500)
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let back = try d.decode(State.self, from: try e.encode(s))
        #expect(back == s)
        // An empty decision is left out of the file, so older versions see what they know
        var plain = s
        plain.decide(1, nil)
        let json = String(decoding: try e.encode(plain), as: UTF8.self)
        #expect(!json.contains("decision") && !json.contains("agentWaitSince"))
        // A broken decision does not lose the job
        let broken = #"{"jobs":[{"id":1,"wrapperPid":5,"decision":{"kind":"maybe"}}]}"#
        #expect(try d.decode(State.self, from: Data(broken.utf8)).jobs.first?.decision == nil)
    }

    @Test func agentTimeoutInTheConfig() throws {
        #expect(Config().agentTimeoutSeconds == 0)
        let c = try JSONDecoder().decode(Config.self, from: Data(#"{"policy": "agent", "agentTimeoutSeconds": 90}"#.utf8))
        #expect(c.agentTimeoutSeconds == 90 && Policy.byAgent(c))
        let negative = try JSONDecoder().decode(Config.self, from: Data(#"{"agentTimeoutSeconds": -5}"#.utf8))
        #expect(negative.agentTimeoutSeconds == 0)
        #expect(Policy.choices(settings: Settings(project: nil, user: URL(fileURLWithPath: "/nonexistent"), bundled: nil))
            .map(\.name) == ["cores", "sims", "agent"])
    }
}

/// The MCP tools, called directly against a scratch state (Store.home)
@Suite struct MCPToolTests {
    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-mcp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// Two waiting jobs whose xq run is this test process (so clean-up keeps them)
    func seed() throws {
        try Store.update { s in
            for (i, p) in ["a", "b"].enumerated() {
                s.jobs.append(Job(id: i + 1, label: p, cwd: "/w/\(p)", argv: ["x"], wrapperPid: getpid(), sims: []))
            }
            s.nextId = 3
            s.history.append(Done(id: 0, label: "old", project: "p", status: 0, started: Date(timeIntervalSinceNow: -60),
                                  ended: Date(), policy: "cores"))
        }
    }

    @Test func listsEveryToolWithAnObjectSchema() {
        let names = XQMCP.tools.map(\.name)
        #expect(names == ["status", "take", "give", "guide", "explain", "wait_for_admit", "history", "admit", "hold", "release", "front", "cancel", "sim_list", "sim_take",
                          "sim_give", "sim_limit", "policy_list", "policy_use", "config_list", "config_use"])
        for t in XQMCP.tools {
            #expect(t.inputSchema.objectValue?["type"] == "object", "\(t.name)")
            #expect((t.description ?? "").count > 20, "\(t.name) needs a description")
            #expect(!(t.description ?? "").contains("\u{2026}"))
        }
        // sim_take waits like take, with the same argument
        for name in ["take", "sim_take", "wait_for_admit"] {
            let props = XQMCP.tools.first { $0.name == name }?.inputSchema.objectValue?["properties"]?.objectValue
            #expect(props?["wait"]?.objectValue?["type"] == "integer", "\(name)")
        }
        let cancel = XQMCP.tools.first { $0.name == "cancel" }
        #expect(cancel?.annotations.destructiveHint == true)
        #expect(cancel?.description?.contains("with care") == true)
    }

    /// An admit is refused while a simulator of the job is lent to someone else, and accepted once it is free
    @Test func admitWaitsForALentSimulator() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try seed()
            try Store.update { s in
                s.jobs[1].sims = ["S1"]
                s.leases.append(Lease(udid: "S1", name: "iPhone 17e", label: "by hand", until: Date(timeIntervalSinceNow: 600)))
            }
            let refused = await XQMCP.call("admit", ["job": 2])
            #expect(refused.isError == true && text(refused).contains("lent to by hand"), "\(text(refused))")
            #expect(Store.readState().jobs[1].decision == nil)
            #expect(throws: XQError.self) { try Control.admit(2, reason: nil, by: "test") }

            // A lease that has run out does not count
            try Store.update { s in s.leases[0].until = Date(timeIntervalSinceNow: -1) }
            #expect(Control.lentSim(of: Store.readState().jobs[1], in: Store.readState()) == nil)
            // Nor does the job's own lease
            try Store.update { s in s.leases = [Lease(udid: "S1", name: "iPhone 17e", label: "b", jobId: 2)] }
            let admitted = await XQMCP.call("admit", ["job": 2])
            #expect(admitted.isError != true, "\(text(admitted))")
            #expect(Store.readState().jobs[1].admitted)
        }
    }

    @Test func admitHoldReleaseAndFront() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try seed()
            let held = await XQMCP.call("hold", ["job": 2, "reason": "after a"])
            #expect(held.isError != true, "\(text(held))")
            #expect(Store.readState().jobs[1].decision?.kind == .hold)
            #expect(Store.readState().jobs[1].decision?.by == "MCP")

            let noReason = await XQMCP.call("hold", ["job": 2])
            #expect(noReason.isError == true && text(noReason).contains("reason"))

            let admitted = await XQMCP.call("admit", ["job": "#2", "reason": "small"])
            #expect(admitted.isError != true)
            let d = Store.readState().jobs[1].decision
            #expect(d?.kind == .admit && d?.reason == "small" && d?.by == "MCP")
            #expect(admitted.structuredContent?.objectValue?["position"] == 2)

            let front = await XQMCP.call("front", ["job": 2])
            #expect(front.isError != true && Store.readState().waiting.map(\.id) == [2, 1])

            let released = await XQMCP.call("release", ["job": 2])
            #expect(released.isError != true && Store.readState().jobs[1].decision == nil)
            let again = await XQMCP.call("release", ["job": 2])
            #expect(again.isError == true && text(again).contains("neither admitted nor held"))

            let missing = await XQMCP.call("admit", ["job": 99])
            #expect(missing.isError == true && text(missing).contains("is not in the queue"))
            let noJob = await XQMCP.call("admit", [:])
            #expect(noJob.isError == true)
            let unknown = await XQMCP.call("nope", nil)
            #expect(unknown.isError == true)
        }
    }

    /// cancel never signals a pid that no longer runs the job's xq run (gone, or taken over by a newer process)
    @Test func cancelLeavesAReusedPidAlone() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let newer = Process()
        newer.executableURL = URL(fileURLWithPath: "/bin/sleep")
        newer.arguments = ["30"]
        try newer.run()
        defer { if newer.isRunning { newer.terminate() } }
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try ended.run()
        ended.waitUntilExit()

        #expect(ProcTable.startTime(of: getpid()).map { $0 <= Date() } == true)
        #expect(ProcTable.startTime(of: ended.processIdentifier) == nil)
        try await Store.$home.withValue(home) {
            let tenMinutesAgo = Date(timeIntervalSinceNow: -600)
            try Store.update { s in
                // Queued ten minutes ago: a process that started just now cannot be its xq run
                var reused = Job(id: 1, label: "reused", cwd: "/w/a", argv: ["sleep"], wrapperPid: newer.processIdentifier, sims: ["S1"],
                                 created: tenMinutesAgo)
                reused.phase = .running
                s.jobs.append(reused)
                s.leases.append(Lease(udid: "S1", name: "iPhone 17e", label: "reused", jobId: 1))
                s.jobs.append(Job(id: 2, label: "ended", cwd: "/w/b", argv: ["true"], wrapperPid: ended.processIdentifier, sims: [],
                                  created: tenMinutesAgo))
            }
            let r = await XQMCP.call("cancel", ["job": 1])
            #expect(r.isError == true && text(r).contains("belongs to another process") && text(r).contains("Nothing was signalled"),
                    "\(text(r))")
            #expect(newer.isRunning, "the newer process got no signal")
            #expect(Store.readState().jobs.map(\.id) == [2] && Store.readState().leases.isEmpty)
            #expect(Store.readState().history.last?.id == 1)

            #expect(throws: XQError.self) { try Control.cancel(2, by: "test") }
            #expect(Store.readState().jobs.isEmpty)
        }
    }

    @Test func cancelSignalsTheXqRun() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        try await Store.$home.withValue(home) {
            try Store.update { s in
                s.jobs.append(Job(id: 1, label: "sleeper", cwd: "/w/a", argv: ["sleep"], wrapperPid: sleeper.processIdentifier, sims: []))
            }
            let r = await XQMCP.call("cancel", ["job": 1])
            #expect(r.isError != true, "\(text(r))")
            #expect(text(r).contains("withdrew #1 sleeper"))
            let gone = await XQMCP.call("cancel", ["job": 7])
            #expect(gone.isError == true && text(gone).contains("is not in the queue"))
        }
        sleeper.waitUntilExit()
        #expect(sleeper.terminationReason == .uncaughtSignal && sleeper.terminationStatus == SIGTERM)
    }

    @Test func historyPoliciesAndConfigs() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try seed()
            let h = await XQMCP.call("history", ["count": 5])
            #expect(text(h).contains("#0") && text(h).contains("old (p)"))
            #expect(h.structuredContent?.objectValue?["jobs"]?.arrayValue?.count == 1)

            let list = await XQMCP.call("policy_list", nil)
            #expect(list.structuredContent?.objectValue?["inUse"] == "cores")
            let use = await XQMCP.call("policy_use", ["name": "agent"])
            #expect(use.isError != true, "\(text(use))")
            #expect(Policy.name(Store.config()) == "agent")
            #expect(Settings.readJSON(home.appendingPathComponent("config.json"))["policy"] as? String == "agent")
            let bad = await XQMCP.call("policy_use", ["name": "no-such-policy"])
            #expect(bad.isError == true)

            let configs = await XQMCP.call("config_list", nil)
            #expect(configs.structuredContent?.objectValue?["inUse"] == "default")
            _ = try Store.newConfig("night")
            let switched = await XQMCP.call("config_use", ["name": "night"])
            #expect(switched.isError != true && Store.activeConfig.name == "night")
            let missing = await XQMCP.call("config_use", ["name": "nowhere"])
            #expect(missing.isError == true)
        }
    }

    @Test func statusAndExplainOnAFakeState() async throws {
        let now = Date()
        var s = State()
        s.jobs = ["a", "b", "c"].enumerated().map { i, p in
            Job(id: i + 1, label: p, cwd: "/w/\(p)", argv: ["xcodebuild", "test"], wrapperPid: Int32(100 + i), sims: [])
        }
        Scheduler.start(1, in: &s, sims: [], now: now.addingTimeInterval(-300))
        s.decide(3, .init(kind: .hold, reason: "later", by: "MCP"))
        let procs = ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") })
        var c = Config()
        c.policy = "agent"
        let r = AdmitHoldTests.roomy
        let snap = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: r, now: now)

        let status = XQMCP.status(snap, history: 5, now: now)
        #expect(status.text.contains("why: waiting for an agent to admit it"))
        let waiting = try #require(status.json["waiting"] as? [[String: Any]])
        #expect(waiting.map { $0["id"] as? Int } == [2, 3])
        let head = try #require(waiting[0]["blocker"] as? [String: Any])
        #expect(head["kind"] as? String == "awaitingAgent" && head["admitWouldHelp"] as? Bool == true)
        #expect((waiting[1]["blocker"] as? [String: Any])?["kind"] as? String == "ahead")
        #expect((waiting[1]["decision"] as? [String: Any])?["reason"] as? String == "later")
        #expect((status.json["running"] as? [[String: Any]])?.first?["id"] as? Int == 1)
        _ = try XQMCP.value(status.json)

        let head2 = try await XQMCP.explain(job: nil, state: s, procs: procs, config: c, resources: r, now: now)
        #expect(head2.json["position"] as? Int == 1)
        #expect((head2.json["blocker"] as? [String: Any])?["kind"] as? String == "awaitingAgent")
        #expect((head2.json["builtinRule"] as? [String: Any])?["allow"] as? Bool == true, "the cores rule alone would let it in")
        #expect((head2.json["ctx"] as? [String: Any])?["occupied"] as? Int == 1)
        #expect(head2.text.contains("ctx:"))

        let third = try await XQMCP.explain(job: 3, state: s, procs: procs, config: c, resources: r, now: now)
        #expect((third.json["blocker"] as? [String: Any])?["kind"] as? String == "ahead")
        #expect((third.json["atHead"] as? [String: Any])?["kind"] as? String == "held")
        _ = try XQMCP.value(third.json)

        await #expect(throws: (any Error).self) {
            try await XQMCP.explain(job: 1, state: s, procs: procs, config: c, resources: r, now: now)
        }
        let nothing = try await XQMCP.explain(job: nil, state: State(), procs: procs, config: Config(), resources: r, now: now)
        #expect(nothing.text.contains("nothing is waiting"))
    }
}

/// `xq mcp` over stdio, as a coding agent starts it
@Suite(.serialized) struct MCPStdioTests {
    /// The xq command, built next to the tests
    static let xq: String? = {
        let fm = FileManager.default
        var candidates = Bundle.allBundles.filter { $0.bundlePath.hasSuffix(".xctest") }
            .map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("xq").path }
        candidates.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../.build/debug/xq").standardizedFileURL.path)
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }()

    /// Lines the server writes to stdout, collected as they come
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private var lines: [String] = []

        func append(_ data: Data) {
            lock.withLock {
                buffer.append(data)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
            }
        }

        var all: [String] { lock.withLock { lines } }
    }

    func send(_ pipe: Pipe, _ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: data)
    }

    /// Waits for the answer with this id
    func answer(_ id: Int, in lines: Lines, seconds: Double = 30) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            for line in lines.all {
                if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], o["id"] as? Int == id { return o }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CancellationError()
    }

    @Test func listsToolsAndAnswersStatus() async throws {
        let xq = try #require(Self.xq, "xq was not built")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-stdio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: xq)
        process.arguments = ["mcp"]
        var env = ProcessInfo.processInfo.environment
        env["XQ_HOME"] = home.path
        env["XQ_POLICY"] = nil
        env["XQ_CONFIG"] = nil
        process.environment = env
        process.currentDirectoryURL = home
        let input = Pipe.unshared(), output = Pipe.unshared(), errors = Pipe.unshared()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let lines = Lines()
        output.fileHandleForReading.readabilityHandler = { h in lines.append(h.availableData) }
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        try send(input, ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                         "params": ["protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any],
                                    "clientInfo": ["name": "xq-tests", "version": "1"]]])
        let initialized = try await answer(1, in: lines)
        let info = (initialized["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        #expect(info?["name"] as? String == "xq" && info?["version"] as? String == XQVersion.current)
        try send(input, ["jsonrpc": "2.0", "method": "notifications/initialized"])

        try send(input, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = ((try await answer(2, in: lines))["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
        #expect(tools.compactMap { $0["name"] as? String } == XQMCP.tools.map(\.name))
        let declared = (tools.first { $0["name"] as? String == "status" }?["outputSchema"] as? [String: Any])?["required"] as? [String]
        #expect(declared?.contains("counts") == true, "status declares its output schema")

        try send(input, ["jsonrpc": "2.0", "id": 3, "method": "tools/call",
                         "params": ["name": "status", "arguments": ["simulators": false]] as [String: Any]])
        let status = try #require((try await answer(3, in: lines))["result"] as? [String: Any])
        #expect(status["isError"] as? Bool != true)
        let structured = try #require(status["structuredContent"] as? [String: Any])
        #expect(structured["policy"] as? String == "cores" && structured["schema"] as? Int == StatusReport.schemaVersion)
        #expect(structured["simulators"] == nil && structured["restartNeeded"] as? Bool == false)
        #expect((structured["waiting"] as? [Any])?.isEmpty == true && (structured["running"] as? [Any])?.isEmpty == true)
        #expect(((status["content"] as? [[String: Any]])?.first?["text"] as? String)?.hasPrefix("xq \(XQVersion.current) (MCP server)\nMachine:") == true)

        // Closing stdin ends the server
        try input.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!process.isRunning, "the server did not exit when its stdin closed")
        output.fileHandleForReading.readabilityHandler = nil

        // Every line on stdout is a JSON-RPC message
        for line in lines.all where !line.isEmpty {
            let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            #expect(o?["jsonrpc"] as? String == "2.0", "not a protocol message on stdout: \(line)")
        }
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("config.json").path), "it used XQ_HOME")
    }
}
