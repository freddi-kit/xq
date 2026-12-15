import Foundation
import Testing
@testable import XQCore

/// policyOptions.autoAdmit: rules a person or an agent writes, which admit by themselves under the agent policy. xq
/// has none of its own: without rules nothing changes
@Suite struct AutoAdmitRuleTests {
    func config(_ json: String) throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }

    func facts(kind: String = "job", label: String = "MyApp UI test", project: String? = "MyApp", gb: Double = 12,
               pressure: Int = 1, thermal: Int = 0, running: Int = 2, since: Double? = 120) -> AutoAdmit.Facts {
        AutoAdmit.Facts(kind: kind, label: label, project: project, availableGB: gb, memoryPressure: pressure,
                        thermal: thermal, running: running, sinceStart: since)
    }

    @Test func readsRulesFromPolicyOptions() throws {
        let c = try config("""
            {"policy": "agent", "policyOptions": {"coreLimit": 15, "autoAdmit": [
              {"label": "MyApp UI test", "minAvailableGB": 10, "maxMemoryPressure": "normal", "maxThermal": "fair", "maxRunning": 4},
              {"name": "shots", "kind": "boot", "maxThermal": 2, "minSecondsSinceStart": 30},
              {"project": "Widgets", "kind": ["job", "turn"], "maxThermal": "hot", "maxMemoryPressure": "Warning"}
            ]}}
            """)
        #expect(c.autoAdmit == [
            AutoAdmit.Rule(position: 1, label: "MyApp UI test", minAvailableGB: 10, maxMemoryPressure: 1, maxThermal: 1, maxRunning: 4),
            AutoAdmit.Rule(position: 2, name: "shots", kinds: ["boot"], maxThermal: 2, minSecondsSinceStart: 30),
            AutoAdmit.Rule(position: 3, project: "Widgets", kinds: ["job", "turn"], maxMemoryPressure: 2, maxThermal: 2),
        ])
        #expect(c.autoAdmit.map(\.title) == ["MyApp UI test", "shots", "rule 3"])
        // Not a key of its own: the config as JSON (the Settings window, new config files) has no autoAdmit
        #expect(ConfigKeys.json(c)["autoAdmit"] == nil)
        // Without rules, or without policyOptions, there are none
        #expect(try config(#"{"policy": "agent"}"#).autoAdmit.isEmpty)
        #expect(try config(#"{"policyOptions": {"maxJobs": 4}}"#).autoAdmit.isEmpty)
        #expect(Config().autoAdmit.isEmpty)
    }

    /// What cannot be read never matches, and says why: a typo must not leave a condition out
    @Test func rulesThatCannotBeReadNeverMatch() throws {
        let c = try config("""
            {"policyOptions": {"autoAdmit": [
              {"label": "MyApp", "minAvailableGb": 10},
              "MyApp",
              {"maxMemoryPressure": "low", "maxThermal": "warmish", "kind": "build", "maxRunning": 2.5, "label": 3},
              {"maxThermal": 7, "minAvailableGB": -1, "maxRunning": 0, "name": ""},
              {"label": "Widgets"}
            ]}}
            """)
        #expect(c.autoAdmit.count == 5)
        #expect(c.autoAdmit[0].problems == ["unknown key minAvailableGb (a rule may have \(AutoAdmit.keys.joined(separator: ", ")))"])
        #expect(c.autoAdmit[1].problems == ["it is not an object of conditions"])
        #expect(c.autoAdmit[2].problems == [
            "label must be text (not empty)",
            "kind must be job, turn, boot, or a list of them",
            "maxMemoryPressure must be normal, warning or critical",
            "maxThermal must be nominal, fair, serious or critical (or 0 to 3)",
            "maxRunning must be a whole number",
        ])
        #expect(c.autoAdmit[3].problems == [
            "name must be text (not empty)",
            "minAvailableGB must be a number of at least 0",
            "maxThermal must be nominal, fair, serious or critical (or 0 to 3)",
            "maxRunning must be a number of at least 1",
        ])
        #expect(c.autoAdmit[4].problems.isEmpty && c.autoAdmit[4].position == 5)
        let v = AutoAdmit.verdict(c.autoAdmit, facts(label: "MyApp UI test"))
        #expect(v.match == nil && v.misses.count == 5)
        #expect(v.misses[4].why == ["the label does not start with \"Widgets\""])
        #expect(AutoAdmit.verdict(c.autoAdmit, facts(label: "Widgets tests")).match?.rule.position == 5)
        #expect(AutoAdmit.summary(c.autoAdmit).hasPrefix("5 rules in policyOptions.autoAdmit (MyApp never matches: unknown key"))
        // Not a list at all
        let notList = try config(#"{"policyOptions": {"autoAdmit": {"label": "MyApp"}}}"#)
        #expect(notList.autoAdmit.map(\.problems) == [["policyOptions.autoAdmit is not a list of rules"]])
        #expect(AutoAdmit.summary([]) == "no rules in policyOptions.autoAdmit")
        #expect(AutoAdmit.summary([AutoAdmit.Rule(position: 1)]) == "1 rule in policyOptions.autoAdmit")
    }

    @Test func eachConditionIsCheckedOnlyWhenWritten() {
        let all = AutoAdmit.Rule(position: 1, label: "MyApp UI", project: "MyApp", kinds: ["job"], minAvailableGB: 10,
                                 maxMemoryPressure: 1, maxThermal: 1, maxRunning: 4, minSecondsSinceStart: 60)
        #expect(all.misses(facts()).isEmpty)
        #expect(all.checked(facts()) == "12.0 GB free, memory pressure normal, thermal normal, 2 running, the last one started 2 min ago")
        #expect(all.misses(facts(kind: "turn")) == ["it is a turn, and the rule is for job"])
        #expect(all.misses(facts(label: "Widgets build")) == ["the label does not start with \"MyApp UI\""])
        #expect(all.misses(facts(project: "Widgets")) == ["the project is Widgets, not MyApp"])
        #expect(all.misses(facts(gb: 8.24)) == ["8.2 GB free (at least 10 needed)"])
        #expect(all.misses(facts(pressure: 2)) == ["memory pressure warning (at most normal)"])
        #expect(all.misses(facts(thermal: 2)) == ["thermal hot (at most warm)"])
        #expect(all.misses(facts(running: 4)) == ["4 running (fewer than 4 needed)"])
        #expect(all.misses(facts(since: 20)) == ["the last one started 20 sec ago (at least 1 min needed)"])
        #expect(all.misses(facts(since: nil)).isEmpty, "nothing running started too recently")
        var boot = all
        boot.kinds = nil
        #expect(boot.misses(facts(kind: "boot", project: nil)) == ["a simulator boot has no project"])
        // A rule with no conditions matches anything: that is what was written
        let any = AutoAdmit.Rule(position: 2)
        #expect(any.misses(facts(gb: 0, pressure: 4, thermal: 3, running: 99)).isEmpty)
        #expect(any.checked(facts()) == "no conditions")
        #expect(AutoAdmit.Rule(position: 1, minSecondsSinceStart: 5).checked(facts(since: nil)) == "nothing running")
    }

    @Test func theFirstRuleThatMatchesWins() {
        let rules = [AutoAdmit.Rule(position: 1, name: "big", minAvailableGB: 20),
                     AutoAdmit.Rule(position: 2, label: "MyApp", maxRunning: 3),
                     AutoAdmit.Rule(position: 3)]
        let v = AutoAdmit.verdict(rules, facts())
        #expect(v.match?.rule.title == "MyApp" && v.match?.reason == "2 running")
        #expect(v.misses.map(\.rule.title) == ["big"])
        #expect(v.text == "rule MyApp matches (2 running)")
        let d = v.match?.decision(at: Date(timeIntervalSince1970: 0))
        #expect(d?.kind == .admit && d?.by == "rule: MyApp" && d?.text == "admitted (rule: MyApp): 2 running" && d?.byRule == true)
        #expect(Job.Decision(kind: .admit, reason: nil, by: "MCP").byRule == false)
        let none = AutoAdmit.verdict(Array(rules.prefix(2)), facts(gb: 4, running: 3))
        #expect(none.match == nil)
        #expect(none.text == "no rule matches (big: 4.0 GB free (at least 20 needed); MyApp: 3 running (fewer than 3 needed))")
        #expect(none.json["matched"] is NSNull)
        #expect(AutoAdmit.verdict([], facts()).text == "no rules in policyOptions.autoAdmit")
    }
}

/// The rules in the queue: under the agent policy only, beyond slots only, as an admit that is recorded
@Suite(.serialized) struct AutoAdmitQueueTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)
    static let tight = Resources(cores: 10, load1: 2, availableGB: 4, totalGB: 64, thermal: 0)

    func config(_ policy: String? = "agent", rules: [AutoAdmit.Rule] = [AutoAdmit.Rule(position: 1, label: "b", minAvailableGB: 10)]) -> Config {
        var c = Config()
        c.watch = ["no-such-process"]
        c.rampSeconds = 0
        c.jobCores = 4
        c.jobGB = 6
        c.reserveGB = 4
        c.policy = policy
        c.autoAdmit = rules
        return c
    }

    /// Job 1 runs, job 2 ("b") waits at the head, job 3 ("c") behind it
    func state(_ now: Date) -> (State, ProcTable) {
        var s = State()
        s.jobs = ["a", "b", "c"].enumerated().map { i, p in
            Job(id: i + 1, label: p, cwd: "/w/\(p)", argv: ["xcodebuild"], wrapperPid: Int32(100 + i), sims: [],
                created: now.addingTimeInterval(-600))
        }
        Scheduler.start(1, in: &s, sims: [], now: now.addingTimeInterval(-300))
        s.nextId = 4
        return (s, ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") }))
    }

    @Test func aMatchingRuleStandsInForAnAdmit() {
        let now = Date()
        var (s, procs) = state(now)
        let c = config()
        let a = Scheduler.admission(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now)
        #expect(a.blocker == nil && a.rule?.rule.title == "b" && a.rule?.reason == "30.0 GB free")
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now) == nil)
        // It does not match: the job waits for an admit as before
        #expect(Scheduler.admission(for: 2, state: s, procs: procs, config: c, resources: { Self.tight }, now: now)
                == (.awaitingAgent(2, nil), nil))
        // Queue order still applies: #3 waits behind #2 even though a rule for it would match
        var forC = c
        forC.autoAdmit = [AutoAdmit.Rule(position: 1, label: "c")]
        #expect(Scheduler.admission(for: 3, state: s, procs: procs, config: forC, resources: { Self.roomy }, now: now).blocker
                == .ahead(s.jobs[1]))
        // Within slots no rule is needed
        var two = c
        two.slots = 2
        #expect(Scheduler.admission(for: 2, state: s, procs: procs, config: two, resources: { Self.tight }, now: now) == (nil, nil))
        // An admit or a hold wins over the rules
        s.decide(2, .init(kind: .hold, reason: "later", by: "test"))
        #expect(Scheduler.admission(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now).blocker
                == .held(2, s.jobs[1].decision!))
        s.decide(2, .init(kind: .admit, reason: nil, by: "test"))
        #expect(Scheduler.admission(for: 2, state: s, procs: procs, config: c, resources: { Self.tight }, now: now) == (nil, nil))
    }

    /// The rules belong to the agent policy: other policies, and the agent's timeout, are as before
    @Test func onlyTheAgentPolicyReadsThem() {
        let now = Date()
        let (s, procs) = state(now)
        var cores = config(nil)
        cores.autoAdmit = [AutoAdmit.Rule(position: 1)]
        guard case .resources? = Scheduler.blocker(for: 2, state: s, procs: procs, config: cores, resources: { Self.tight }, now: now) else {
            Issue.record("the cores rule should decide on a tight Mac whatever the rules say"); return
        }
        #expect(Scheduler.admission(for: 2, state: s, procs: procs, config: config("mine.js"), resources: { Self.roomy },
                                    policy: .init(allow: false, reason: "no"), now: now) == (.policy("no"), nil))
        // After agentTimeoutSeconds, the cores rule decides, not the rules
        var timed = config(rules: [AutoAdmit.Rule(position: 1, minAvailableGB: 100)])
        timed.agentTimeoutSeconds = 10
        var waited = s
        waited.jobs[1].agentWaitSince = now.addingTimeInterval(-60)
        #expect(Scheduler.admission(for: 2, state: waited, procs: procs, config: timed, resources: { Self.roomy }, now: now) == (nil, nil))
        // The built-in rule alone (ctx.builtin) never reads them
        #expect(Scheduler.builtinRule(for: s.jobs[1], state: s, procs: procs, config: config(), resources: Self.tight, now: now) != nil)
    }

    /// A simulator the job needs that is lent to someone else: nothing is admitted, as an admit would be refused
    @Test func noAdmitWhileItsSimulatorIsLent() {
        let now = Date()
        var (s, procs) = state(now)
        s.jobs[1].sims = ["S1"]
        s.leases = [Lease(udid: "S1", name: "iPhone 17e", label: "someone", id: 9)]
        let a = Scheduler.admission(for: 2, state: s, procs: procs, config: config(), resources: { Self.roomy }, now: now)
        #expect(a.blocker == .simLeased(s.leases[0]) && a.rule == nil)
    }

    /// Through the state: the rule's admit is the job's decision, the history names the rule, and wait_for_admit says
    /// so when it tells that the job started
    @Test func theAdmitIsRecorded() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-auto-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let now = Date()
            let (start, procs) = state(now)
            try Store.update { s in s = start }
            let c = config()
            let waits = try Store.update { s in
                Turn.advance(2, in: &s, procs: procs, config: c, resources: Self.tight, policy: nil, policyName: "agent",
                             sims: [], take: nil, now: now)
            }
            #expect(waits == .waiting(.awaitingAgent(2, nil)))
            #expect(Store.readState().jobs[1].decision == nil)
            let started = try Store.update { s in
                Turn.advance(2, in: &s, procs: procs, config: c, resources: Self.roomy, policy: nil, policyName: "agent",
                             sims: [], take: nil, now: now)
            }
            guard case .started(let job) = started else { Issue.record("the rule should let #2 start"); return }
            #expect(job.decision?.text == "admitted (rule: b): 30.0 GB free")
            #expect(job.policy == "agent (rule: b)")
            let s = Store.readState()
            let cursor = AdmitWaits.Cursor(time: now, mine: [2: .waiting])
            let own = AdmitWaits.ownChanges(s, mine: [2: .running], cursor: cursor, answered: [])
            #expect(own.changes.map(\.text) == ["#2 b started (admitted (rule: b): 30.0 GB free)"])
            var done = s
            Scheduler.finish(2, status: 0, in: &done, now: now)
            #expect(done.history.last?.policy == "agent (rule: b)")
            #expect(Format.historyLine(done.history.last!).hasSuffix("policy agent (rule: b)"))
        }
    }

    /// explain says which rule matches or why none does, and status counts the rules
    @Test func explainAndStatusSayIt() async throws {
        let now = Date()
        let (s, procs) = state(now)
        let c = config(rules: [AutoAdmit.Rule(position: 1, label: "b", minAvailableGB: 10), AutoAdmit.Rule(position: 2, kinds: ["turn"])])
        let tight = try await XQMCP.explain(job: 2, state: s, procs: procs, config: c, resources: Self.tight, now: now)
        #expect(tight.text.contains("now: waits: waiting for an agent to admit it"))
        #expect(tight.text.contains("""
            auto-admit: no rule matches (b: 4.0 GB free (at least 10 needed); rule 2: it is a job, and the rule is for turn): \
            beyond slots it waits for an admit
            """), "\(tight.text)")
        #expect(tight.text.contains("unless a rule in policyOptions.autoAdmit matches"))
        let roomy = try await XQMCP.explain(job: 2, state: s, procs: procs, config: c, resources: Self.roomy, now: now)
        #expect(roomy.text.contains("now: may start at its next check"))
        #expect(roomy.text.contains("auto-admit: rule b matches (30.0 GB free): it is admitted beyond slots once nothing else stops it"))
        #expect((roomy.json["autoAdmit"] as? [String: Any])?["matched"] as? String == "b")
        var held = s
        held.decide(2, .init(kind: .hold, reason: "later", by: "test"))
        let h = try await XQMCP.explain(job: 2, state: held, procs: procs, config: c, resources: Self.roomy, now: now)
        #expect(h.text.contains("auto-admit: not asked (held)"))
        let none = try await XQMCP.explain(job: nil, state: State(), procs: procs, config: c, resources: Self.roomy, now: now)
        #expect(none.text.contains("auto-admit: 2 rules in policyOptions.autoAdmit"))
        // Under another policy, explain says nothing of them
        let cores = try await XQMCP.explain(job: 2, state: s, procs: procs, config: config(nil), resources: Self.roomy, now: now)
        #expect(!cores.text.contains("auto-admit"))

        let snap = await Snapshot.make(state: State(), config: c, procs: ProcTable([]), sims: [], resources: Self.roomy, now: now)
        #expect(snap.slotText.hasSuffix("beyond slots 1); auto-admit rules: 2"))
        let busy = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy, now: now)
        #expect(busy.headBlocker == nil, "the rule matches, so the head starts at its next check")
        var running = s
        Scheduler.start(2, in: &running, sims: [], now: now)
        Scheduler.start(3, in: &running, sims: [], now: now)
        let idle = await Snapshot.make(state: running, config: c, procs: procs, sims: [], resources: Self.roomy, now: now)
        #expect(idle.roomText.hasSuffix("or when a rule in policyOptions.autoAdmit matches it"))
    }
}

/// The boot of a simulator for a loan: a rule for kind boot (or any kind) stands in for the admit
@Suite(.serialized) struct AutoAdmitBootTests {
    let off = Sim(udid: "S1-UDID", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false)
    let roomy = { Resources(cores: 10, load1: 0, availableGB: 30, totalGB: 64, thermal: 0) }
    var procs: ProcTable { ProcTable([Proc(pid: 500, ppid: 1, args: "xq run"), Proc(pid: 600, ppid: 1, args: "xq sim take")]) }

    func config(_ rules: [AutoAdmit.Rule]) -> Config {
        var c = Config()
        c.watch = ["no-such-process"]
        c.rampSeconds = 0
        c.policy = "agent"
        c.autoAdmit = rules
        return c
    }

    func busy(_ now: Date) -> (State, SimWait) {
        var s = State()
        var job = Job(id: 1, label: "MyApp build", cwd: "/w/MyApp", argv: ["xcodebuild"], wrapperPid: 500, sims: [],
                      created: now.addingTimeInterval(-600))
        job.phase = .running
        job.started = now.addingTimeInterval(-600)
        s.jobs = [job]
        let w = SimWait(id: 2, udid: off.udid, name: off.name, label: "Sketchbook shots", waiter: 600, owner: nil, minutes: 5, since: now)
        s.simWaits = [w]
        s.nextId = 3
        return (s, w)
    }

    @Test func aRuleLetsItBoot() throws {
        let now = Date()
        let (s, w) = busy(now)
        let jobsOnly = config([AutoAdmit.Rule(position: 1, kinds: ["job", "turn"])])
        #expect(Lending.blocker(w, state: s, procs: procs, config: jobsOnly, sims: [off], resources: roomy, now: now)
                == .room(.awaitingAgent(2, nil)))
        let forBoots = config([AutoAdmit.Rule(position: 1, name: "shots", kinds: ["boot"], maxRunning: 2)])
        #expect(Lending.blocker(w, state: s, procs: procs, config: forBoots, sims: [off], resources: roomy, now: now) == nil)
        let (_, rule) = Scheduler.bootAdmission(w, state: s, procs: procs, config: forBoots, sims: [off], resources: roomy, now: now)
        #expect(rule?.reason == "1 running")
        // maxBootedSimulators still holds: a rule only stands in for an admit
        var limited = forBoots
        limited.maxBootedSimulators = 1
        let other = Sim(udid: "S2", name: "iPad", runtime: off.runtime, booted: true)
        #expect(Lending.blocker(w, state: s, procs: procs, config: limited, sims: [off, other], resources: roomy, now: now)
                == .room(.booted(1, 1)))

        // Through the state: the loan keeps the rule's admit, and wait_for_admit says so
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-auto-boot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            try Store.update { $0 = s }
            guard case .lent(let l) = try Lending.step(w.id, procs: procs, config: forBoots, sims: [off], resources: roomy, now: now) else {
                Issue.record("the rule should let it boot"); return
            }
            #expect(l.boot && l.decision?.text == "admitted (rule: shots): 1 running")
            #expect(Store.readState().leases.first?.decision?.text == l.decision?.text, "kept in the state file")
            let own = AdmitWaits.ownChanges(Store.readState(), mine: [:], cursor: AdmitWaits.Cursor(time: now, mine: [2: .waiting]),
                                            answered: [])
            #expect(own.changes.map(\.text) == ["#2 Sketchbook shots: iPhone 17e is lent to it (admitted (rule: shots): 1 running)"])
        }
    }
}
