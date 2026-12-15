import Foundation
import os

/// Queue rules (looks only at the state and the process list, so tests can pass fakes)
public enum Scheduler {
    /// Why a job is waiting
    public enum Blocker: Equatable, Sendable {
        /// Another job is waiting ahead
        case ahead(Job)
        /// All slots are taken (running jobs, xcodebuild etc. outside xq, number of slots)
        case full([Job], [Proc], Int)
        /// A solo job is involved (that job, or whatever is ahead of a job that wants to run alone)
        case solo(Job)
        /// A job for the same project (same DerivedData) is running
        case sameProject(Job)
        /// An xcodebuild using the same DerivedData is running outside xq
        case sameProjectForeign(Proc)
        /// Waiting for the last started job to ramp up before admitting another (seconds left)
        case ramp(Int)
        /// The machine has no room
        case resources(String)
        /// The simulator is lent to someone else
        case simLeased(Lease)
        /// Someone came earlier to borrow the simulator (xq sim take, the MCP tool sim_take)
        case simWaited(SimWait)
        /// The custom policy decided to wait
        case policy(String)
        /// A hold keeps the job waiting (job id, the hold)
        case held(Int, Job.Decision)
        /// Booting a simulator for a loan would go beyond maxBootedSimulators (booted or booting now, the limit)
        case booted(Int, Int)
        /// The agent policy: waiting for an agent or a person to admit the job (job id, seconds until the built-in
        /// rule decides instead, if agentTimeoutSeconds is set)
        case awaitingAgent(Int, Int?)

        public var text: String {
            switch self {
            case .ahead(let j): "#\(j.id) \(j.label) (\(j.project)) is waiting ahead"
            case .full(let js, let ps, let n):
                ((js.map { "#\($0.id) \($0.label) (\($0.project))" } + ProcTable.collapsed(ps).map { "\($0.displayName) pid \($0.pid) outside xq" })
                    .joined(separator: ", ")) + " running (slots: \(n))"
            case .solo(let j): "#\(j.id) \(j.label) runs alone"
            case .sameProject(let j): "#\(j.id) \(j.label) for the same project is running"
            case .sameProjectForeign(let p): "\(p.displayName) pid \(p.pid) with the same DerivedData is running outside xq"
            case .ramp(let s): "watching the job that just started ramp up (\(Format.duration(s)) left)"
            case .resources(let why): why
            case .simLeased(let l): "simulator \(l.name) is lent to \(l.holder)"
            case .simWaited(let w): "#\(w.id) \(w.label) waits for simulator \(w.name) first"
            case .policy(let why): why
            case .held(let id, let d): "\(d.text) (until xq admit \(id) or xq release \(id))"
            case .booted(let n, let limit): "\(n) of at most \(limit) simulators are booted (maxBootedSimulators)"
            case .awaitingAgent(let id, let left):
                "waiting for an agent to admit it (xq admit \(id), or the MCP tool admit)"
                    + (left.map { ", or the built-in rule decides in \(Format.duration($0))" } ?? "")
            }
        }

        /// A short name for the kind of reason (for the MCP tools)
        public var kind: String {
            switch self {
            case .ahead: "ahead"
            case .full: "full"
            case .solo: "solo"
            case .sameProject: "sameProject"
            case .sameProjectForeign: "sameProjectForeign"
            case .ramp: "ramp"
            case .resources: "resources"
            case .simLeased: "simLeased"
            case .simWaited: "simWaited"
            case .policy: "policy"
            case .held: "held"
            case .booted: "booted"
            case .awaitingAgent: "awaitingAgent"
            }
        }

        /// Whether the job waits only for room beyond slots, which an admit would skip (not for queue order,
        /// DerivedData, a simulator, --solo or a hold). A solo job that waits for others to finish is not
        public func waitsForRoom(_ job: Job) -> Bool {
            switch self {
            case .full: !job.solo
            case .ramp, .resources, .policy, .awaitingAgent, .booted: true
            default: false
            }
        }
    }

    /// The processes of running jobs whose descendants are inside xq (Job.roots)
    public static func managedRoots(_ s: State) -> [Int32] { s.running.flatMap(\.roots) }

    /// The processes that wait in xq or run inside it: a script above one of them is respecting the queue
    /// (ProcTable.foreign)
    public static func waiters(_ s: State) -> [Int32] {
        s.jobs.flatMap { [$0.wrapperPid] + $0.inside } + s.simWaits.map(\.waiter)
    }

    /// Cleanup: removes jobs whose xq run (or, for a take, owner) has died, takes that ran out of time, and leases that
    /// have expired or whose job is gone. Returns the removed jobs.
    /// Jobs and leases added between taking the process table and taking the lock are kept even if missing from the table (under high load
    /// ps can take several seconds, and jobs added meanwhile used to disappear). If the table is empty (ps failed), nothing is considered dead
    @discardableResult
    public static func tidy(_ s: inout State, procs: ProcTable, now: Date = Date()) -> [Job] {
        let known = !procs.procs.isEmpty
        let gone = { (pid: Int32, since: Date) in known && since <= procs.taken && procs.dead(pid) }
        let dead = s.jobs.filter { gone($0.wrapperPid, $0.created) }
        let table = "\(procs.procs.count) entries, taken at \(procs.taken.formatted(.iso8601))"
        for j in dead {
            let what = "#\(j.id) \(j.label) (\(j.phase == .running ? "running" : "waiting"), xq run pid \(j.wrapperPid))"
            Log.tidy.notice("removed \(what, privacy: .public): xq run is gone (table had \(table, privacy: .public))")
            // A take ends normally when its owner does (the agent session or the shell that took it)
            s.record(j, status: j.phase == .running ? (j.isTake ? 0 : -1) : nil, at: now)
        }
        s.jobs.removeAll { j in dead.contains { $0.id == j.id } }
        // A turn taken without a command that nobody gave back ends at its time limit
        let expired = s.jobs.filter { $0.isTake && $0.phase == .running && ($0.until.map { $0 <= now } ?? false) }
        for j in expired {
            Log.tidy.notice("ended #\(j.id, privacy: .public) \(j.label, privacy: .public): the turn taken without a command ran out of time")
            s.record(j, status: Format.timeRanOut, at: now)
        }
        s.jobs.removeAll { j in expired.contains { $0.id == j.id } }
        // An xq run inside a take that died without taking itself out (a real table asks the kernel too, so one that
        // started after the table was taken is kept)
        for i in s.jobs.indices where !s.jobs[i].inside.isEmpty {
            let gone = s.jobs[i].inside.filter { known && procs.dead($0) }
            if gone.isEmpty { continue }
            s.jobs[i].inside.removeAll(where: gone.contains)
            let id = s.jobs[i].id
            Log.tidy.notice("#\(id, privacy: .public): xq run pids \(gone.map(String.init).joined(separator: " "), privacy: .public) inside it are gone")
        }
        // A wait to borrow a simulator whose waiter (xq sim take, or the MCP server) has exited
        let deadWaits = s.simWaits.filter { gone($0.waiter, $0.since) }
        for w in deadWaits {
            Log.tidy.notice("dropped #\(w.id, privacy: .public) \(w.label, privacy: .public), waiting for \(w.name, privacy: .public): waiter pid \(w.waiter, privacy: .public) is gone")
        }
        s.simWaits.removeAll { w in deadWaits.contains { $0.id == w.id } }
        let ids = Set(s.jobs.map(\.id))
        var stale: [(Lease, String)] = []
        s.leases.removeAll { l in
            let why: String? = if let o = l.ownerPid, gone(o, l.since) { "owner pid \(o) is gone" }
                else if let j = l.jobId { ids.contains(j) ? nil : "job #\(j) is gone" }
                else if let u = l.until, u < now { "it expired at \(u.formatted(.iso8601))" }
                else { nil }
            if let why { stale.append((l, why)) }
            return why != nil
        }
        for (l, why) in stale {
            let what = "\(l.name) (\(l.udid)) lent to \(l.holder)"
            Log.tidy.notice("removed the lease of \(what, privacy: .public): \(why, privacy: .public)")
        }
        return dead + expired
    }

    /// Why job id cannot start now (nil means it may start).
    /// Up to slots jobs always run. Beyond that, up to maxSlots, one more is admitted only when the machine has room.
    /// Always enforced: queue order, --solo, the same DerivedData, simulator leases, and a hold. An admit skips the room
    /// check only (the policy, maxSlots, ramp-up and the machine). The agent policy waits for an admit beyond slots,
    /// or for agentTimeoutSeconds, after which the built-in rule (cores) decides; a rule in policyOptions.autoAdmit
    /// that matches lets it past as an admit would (admission tells which)
    public static func blocker(for id: Int, state s: State, procs: ProcTable, config: Config,
                               resources: () -> Resources = { Resources.current() }, policy: Policy.Decision? = nil,
                               now: Date = Date()) -> Blocker? {
        admission(for: id, state: s, procs: procs, config: config, resources: resources, policy: policy, now: now).blocker
    }

    /// blocker, and the auto-admit rule that lets the job past the room check under the agent policy (nil when none
    /// was needed, or something else stops the job: then nothing is admitted). Turn.advance records it as the job's admit
    public static func admission(for id: Int, state s: State, procs: ProcTable, config: Config,
                                 resources: () -> Resources = { Resources.current() }, policy: Policy.Decision? = nil,
                                 now: Date = Date()) -> (blocker: Blocker?, rule: AutoAdmit.Match?) {
        guard let job = s.jobs.first(where: { $0.id == id }) else { return (nil, nil) }
        // First come, first served (nobody overtakes a job waiting for a simulator either), except a job that waits
        // for a simulator lent to this job's own script or shell: that loan ends only after this job, so waiting
        // behind it would never end. This job does not use that simulator, so nobody shares it
        let mine = Set(procs.ancestors(of: job.wrapperPid))
        func waitsForMyLoan(_ w: Job) -> Bool {
            s.leases.contains { l in
                l.jobId == nil && w.sims.contains(l.udid) && !job.sims.contains(l.udid)
                    && [l.ownerPid, l.taker].contains { $0.map(mine.contains) == true }
            }
        }
        if let first = s.waiting.first(where: { $0.id == id || !waitsForMyLoan($0) }), first.id != id { return (.ahead(first), nil) }
        // A hold keeps the job (and those behind it) waiting until it is admitted or released
        if let d = job.decision, d.kind == .hold { return (.held(id, d), nil) }
        let running = s.running
        let foreign = procs.foreign(watch: config.watch, managedRoots: managedRoots(s), waiters: waiters(s))
        // Outside xq, a script and the xcodebuild inside it count as one
        let foreignRoots = procs.roots(of: foreign)
        if let j = running.first(where: \.solo) { return (.solo(j), nil) }
        let occupied = running.count + foreignRoots.count
        let cap = max(1, config.slots)
        if job.solo, occupied > 0 { return (.full(running, foreign, cap), nil) }
        let exclusive = config.exclusiveDerivedData
        if let j = running.first(where: { $0.clashes(with: job, exclusiveDerivedData: exclusive) }) { return (.sameProject(j), nil) }
        if let p = foreign.first(where: {
            $0.derivedDataPath.map { ($0 as NSString).standardizingPath } == job.projectKey
                && !XcodeAction.mayShare($0.readsProductsOnly, $0.isTest, job.readsProductsOnly, job.isTest, exclusive: exclusive)
        }) {
            return (.sameProjectForeign(p), nil)
        }
        var rule: AutoAdmit.Match?
        if occupied >= cap, !job.admitted {
            let room = roomBlocker(job, state: s, procs: procs, config: config, resources: resources, policy: policy,
                                   running: running, foreign: foreign, foreignRoots: foreignRoots, now: now)
            if let b = room.blocker { return (b, nil) }
            rule = room.rule
        }
        for u in job.sims {
            if let l = s.leases.first(where: { $0.udid == u && $0.jobId != id }) { return (.simLeased(l), nil) }
            if let w = s.simWaits.first(where: { $0.udid == u && $0.id < job.id }) { return (.simWaited(w), nil) }
        }
        // A loan it uses as it is: only while xq shuts it down (then the job boots it once that is done)
        for u in job.loans {
            if let l = s.leases.first(where: { $0.udid == u && $0.shutdown }) { return (.simLeased(l), nil) }
        }
        return (nil, rule)
    }

    /// Beyond slots: whether the policy (or the built-in rule) says there is room for this job. Under the agent
    /// policy, the auto-admit rule that lets it in instead of an admit, if one matches
    static func roomBlocker(_ job: Job, state s: State, procs: ProcTable, config: Config, resources: () -> Resources,
                            policy: Policy.Decision?, running: [Job], foreign: [Proc], foreignRoots: [Proc],
                            now: Date) -> (blocker: Blocker?, rule: AutoAdmit.Match?) {
        // Custom policy: the script decides anything beyond slots
        if let p = policy { return (p.allow ? nil : .policy(p.reason), nil) }
        let occupied = running.count + foreignRoots.count
        let youngest = (running.compactMap { $0.started.map { now.timeIntervalSince($0) } } + foreignRoots.map { Double($0.elapsed) }).min()
        if let b = agentBlocker(job.id, since: job.agentWaitSince, config: config, now: now) {
            guard !config.autoAdmit.isEmpty else { return (b, nil) }
            let facts = AutoAdmit.Facts(kind: job.isTake ? "turn" : "job", label: job.label, project: job.project,
                                        resources: resources(), running: occupied, sinceStart: youngest)
            if let m = AutoAdmit.verdict(config.autoAdmit, facts).match { return (nil, m) }
            return (b, nil)
        }
        let machine = resources()
        let top = Planner.capacity(config: config, resources: machine, history: s.history).slots
        if occupied >= top { return (.full(running, foreign, top), nil) }
        // Extra slots: once the last started job has ramped up, decide by looking at the machine
        if let y = youngest, y < config.rampSeconds { return (.ramp(Int((config.rampSeconds - y).rounded(.up))), nil) }
        let e = Planner.estimate(for: job, history: s.history, config: config, resources: machine)
        let own = config.discountOwnJobs ? ownCores(state: s, procs: procs) : 0
        let builds = Planner.buildsOnly(config) ? buildCores(state: s, procs: procs, foreignRoots: foreignRoots) : 0
        if let why = Planner.shortage(e, config: config, resources: machine, ownCores: own, buildCores: builds) { return (.resources(why), nil) }
        return (nil, nil)
    }

    /// What the auto-admit rules see for a job or turn now (explain): its kind, label and project, the machine, how
    /// many run (as slots count them) and how long ago the last one started
    public static func autoAdmitFacts(for job: Job, state s: State, procs: ProcTable, config: Config, resources: Resources,
                                      now: Date = Date()) -> AutoAdmit.Facts {
        let foreign = procs.foreign(watch: config.watch, managedRoots: managedRoots(s), waiters: waiters(s))
        let roots = procs.roots(of: foreign)
        let youngest = (s.running.compactMap { $0.started.map { now.timeIntervalSince($0) } } + roots.map { Double($0.elapsed) }).min()
        return AutoAdmit.Facts(kind: job.isTake ? "turn" : "job", label: job.label, project: job.project, resources: resources,
                               running: s.running.count + roots.count, sinceStart: youngest)
    }

    /// Under the agent policy: waiting for an agent or a person to admit number id (since: when it first waited).
    /// nil under another policy, or once agentTimeoutSeconds have passed: then the built-in rule (cores) decides
    static func agentBlocker(_ id: Int, since: Date?, config: Config, now: Date) -> Blocker? {
        guard Policy.byAgent(config) else { return nil }
        let timeout = config.agentTimeoutSeconds
        let waited = now.timeIntervalSince(since ?? now)
        if timeout <= 0 { return .awaitingAgent(id, nil) }
        if waited < timeout { return .awaitingAgent(id, Int((timeout - waited).rounded(.up))) }
        return nil
    }

    /// Whether wait w boots its simulator once lent: it was not asked not to (xq sim take --no-boot), and the
    /// simulator is shut down
    public static func boots(_ w: SimWait, sims: [Sim]) -> Bool {
        w.boots && sims.first { $0.udid == w.udid }?.booted == false
    }

    /// Why wait w may not boot its simulator yet (nil means it may). First, at most maxBootedSimulators may be booted
    /// (counting those lent to boot that are still booting). Then booting one takes room, as one more job does:
    /// while fewer than slots are busy it always may, and beyond slots the policy decides (a script, an agent's
    /// admit, or the built-in rule with a simulator's estimate, Planner.boot). Lending a booted simulator, or one
    /// that is not to be booted, needs no room, and an admit skips this check. The ramp-up pause also counts the
    /// last simulator booted for a loan, whose load does not show yet
    public static func bootBlocker(_ w: SimWait, state s: State, procs: ProcTable, config: Config, sims: [Sim],
                                   resources: () -> Resources = { Resources.current() }, policy: Policy.Decision? = nil,
                                   now: Date = Date()) -> Blocker? {
        bootAdmission(w, state: s, procs: procs, config: config, sims: sims, resources: resources, policy: policy, now: now).blocker
    }

    /// bootBlocker, and the auto-admit rule that lets the boot happen under the agent policy instead of an admit
    /// (nil when none was needed). maxBootedSimulators still applies: a rule only stands in for an admit
    public static func bootAdmission(_ w: SimWait, state s: State, procs: ProcTable, config: Config, sims: [Sim],
                                     resources: () -> Resources = { Resources.current() }, policy: Policy.Decision? = nil,
                                     now: Date = Date()) -> (blocker: Blocker?, rule: AutoAdmit.Match?) {
        guard boots(w, sims: sims), !w.admitted else { return (nil, nil) }
        if let limit = config.maxBootedSimulators {
            let booting = s.leases.filter { l in l.boot && sims.first { $0.udid == l.udid }?.booted == false }.count
            let n = sims.filter(\.booted).count + booting
            if n >= limit { return (.booted(n, limit), nil) }
        }
        let running = s.running
        let foreign = procs.foreign(watch: config.watch, managedRoots: managedRoots(s), waiters: waiters(s))
        let foreignRoots = procs.roots(of: foreign)
        if running.count + foreignRoots.count < max(1, config.slots) { return (nil, nil) }
        if let p = policy { return (p.allow ? nil : .policy(p.reason), nil) }
        let youngest = (running.compactMap { $0.started.map { now.timeIntervalSince($0) } } + foreignRoots.map { Double($0.elapsed) }
            + s.leases.filter(\.boot).map { now.timeIntervalSince($0.since) }).min()
        if let b = agentBlocker(w.id, since: w.agentWaitSince, config: config, now: now) {
            guard !config.autoAdmit.isEmpty else { return (b, nil) }
            let facts = autoAdmitFacts(boot: w, resources: resources(), running: running.count + foreignRoots.count,
                                       sinceStart: youngest)
            if let m = AutoAdmit.verdict(config.autoAdmit, facts).match { return (nil, m) }
            return (b, nil)
        }
        let machine = resources()
        if let y = youngest, y < config.rampSeconds { return (.ramp(Int((config.rampSeconds - y).rounded(.up))), nil) }
        let own = config.discountOwnJobs ? ownCores(state: s, procs: procs) : 0
        let builds = Planner.buildsOnly(config) ? buildCores(state: s, procs: procs, foreignRoots: foreignRoots) : 0
        if let why = Planner.shortage(Planner.boot, config: config, resources: machine, ownCores: own, buildCores: builds) {
            return (.resources(why), nil)
        }
        return (nil, nil)
    }

    /// What the auto-admit rules see for the boot of wait w's simulator: kind boot, its label, no project
    static func autoAdmitFacts(boot w: SimWait, resources: Resources, running: Int, sinceStart: Double?) -> AutoAdmit.Facts {
        AutoAdmit.Facts(kind: "boot", label: w.label, project: nil, resources: resources, running: running, sinceStart: sinceStart)
    }

    /// What the built-in rule alone says about booting wait w's simulator, without its admit: ctx.builtin of a policy
    /// script asked about it. Under the agent policy, the cores rule
    public static func builtinBootRule(for w: SimWait, state s: State, procs: ProcTable, config: Config, sims: [Sim],
                                       resources r: Resources, now: Date = Date()) -> Blocker? {
        var c = config
        if Policy.byAgent(c) { c.policy = nil }
        var plain = w
        plain.decision = nil
        return bootBlocker(plain, state: s, procs: procs, config: c, sims: sims, resources: { r }, now: now)
    }

    /// What the built-in rule alone says about a job (nil job: an ordinary job to come): cores or sims, with the
    /// always-enforced rules, but without the job's admit or hold. Under the agent policy, the cores rule.
    /// This is ctx.builtin of a policy script
    public static func builtinRule(for job: Job?, state s: State, procs: ProcTable, config: Config, resources r: Resources,
                                   now: Date = Date()) -> Blocker? {
        var c = config
        if Policy.byAgent(c) { c.policy = nil }
        guard let job else {
            let e = Planner.estimate(for: nil, history: s.history, config: c, resources: r)
            return Planner.shortage(e, config: c, resources: r).map(Blocker.resources)
        }
        var plain = s
        if let i = plain.jobs.firstIndex(where: { $0.id == job.id }) { plain.jobs[i].decision = nil }
        return blocker(for: job.id, state: plain, procs: procs, config: c, resources: { r }, now: now)
    }

    /// After a blocker was found under the lock: the first time a job waits for an agent, remember when, so that
    /// agentTimeoutSeconds counts from then
    public static func note(_ blocker: Blocker?, for id: Int, in s: inout State, now: Date = Date()) {
        guard case .awaitingAgent? = blocker, let i = s.jobs.firstIndex(where: { $0.id == id }),
              s.jobs[i].agentWaitSince == nil else { return }
        s.jobs[i].agentWaitSince = now
    }

    /// Start: mark the job running and lend it its simulators
    public static func start(_ id: Int, in s: inout State, sims: [Sim], now: Date = Date()) {
        guard let i = s.jobs.firstIndex(where: { $0.id == id }) else { return }
        s.jobs[i].phase = .running
        s.jobs[i].started = now
        let job = s.jobs[i]
        for u in job.sims where !s.leases.contains(where: { $0.udid == u }) {
            let name = sims.first { $0.udid == u }?.name ?? u
            s.leases.append(Lease(udid: u, name: name, label: "#\(job.id) \(job.label)", jobId: job.id, since: now))
            Log.sims.notice("lent \(name, privacy: .public) (\(u, privacy: .public)) to #\(job.id, privacy: .public) \(job.label, privacy: .public)")
        }
    }

    /// Finished: remove the job and its leases, and record it in history
    public static func finish(_ id: Int, status: Int32?, in s: inout State, now: Date = Date()) {
        guard let j = s.jobs.first(where: { $0.id == id }) else { return }
        s.record(j, status: status, at: now)
        s.jobs.removeAll { $0.id == id }
        let returned = s.leases.filter { $0.jobId == id }
        s.leases.removeAll { $0.jobId == id }
        let what = "#\(j.id) \(j.label) (\(j.project))"
        if let started = j.started {
            let result = Format.status(status), took = Format.duration(Int(now.timeIntervalSince(started)))
            Log.queue.notice("finished \(what, privacy: .public): \(result, privacy: .public) after \(took, privacy: .public)")
        } else {
            let waited = Format.duration(Int(now.timeIntervalSince(j.created)))
            Log.queue.notice("withdrew \(what, privacy: .public) after waiting \(waited, privacy: .public)")
        }
        for l in returned {
            Log.sims.notice("returned \(l.name, privacy: .public) (\(l.udid, privacy: .public)) from #\(j.id, privacy: .public)")
        }
    }

    /// Cores currently used by builds and simulators (xq jobs, watched processes outside xq, booted simulators)
    public static func buildCores(state s: State, procs: ProcTable, foreignRoots: [Proc]) -> Double {
        procs.buildCores(roots: managedRoots(s) + foreignRoots.map(\.pid))
    }

    /// Cores currently used by jobs running inside xq (descendants and processes inside borrowed simulators)
    public static func ownCores(state s: State, procs: ProcTable) -> Double {
        s.running.reduce(0) { sum, j in
            sum + procs.usage(of: j.roots, sims: simsInUse(by: j, state: s, procs: procs), footprint: { _ in nil }).cores
        }
    }

    /// Simulators used by a running job (Job.roots)
    public static func simsInUse(by job: Job, state s: State, procs: ProcTable) -> [String] {
        // The agent process above an MCP take is shared with other agents: its leases are not this turn's
        let shared = job.agentTake ? Set(procs.ancestors(of: job.wrapperPid)) : []
        return simsInUse(by: job.id, roots: job.roots, excluding: shared, state: s, procs: procs)
    }

    /// Simulators used by a job: the job's leases (xq run --sim), plus those borrowed with sim take --owner
    /// by the script that started the job (an ancestor of one of its roots, other than those in excluding)
    public static func simsInUse(by id: Int, roots: [Int32], excluding: Set<Int32> = [], state s: State,
                                 procs: ProcTable) -> [String] {
        let up = Set(roots.flatMap { procs.ancestors(of: $0) }).subtracting(excluding)
        var out: [String] = []
        for l in s.leases where l.jobId == id || l.ownerPid.map(up.contains) == true {
            if !out.contains(l.udid) { out.append(l.udid) }
        }
        return out
    }

    /// Simulators that may be shut down: booted, not leased, not planned for any job (waiting ones included),
    /// and with no process using it (ProcTable.simUsers) and no installed app running inside (ProcTable.simAppStarts) that
    /// started after it was last given back (State.simReturned). What was already running then was left by whoever held it: an
    /// app left open, or a helper such as idb_companion that stays per simulator. What started later, or in a simulator xq never
    /// lent, counts, and so does a watched process (an xcodebuild outside xq) whenever it started. An idb_companion never counts
    /// while config.idleShutdownIgnoresIdb is on (the default). Those in keepBooted are excluded.
    /// With config.idleShutdownWhileWaiting (the default), one that only waiting jobs hold (waitingHolds) counts down too.
    /// Returns those that have stayed this way for config.idleShutdownMinutes (the caller shuts them down). Advances s.simIdleSince
    public static func idleSims(_ s: inout State, sims: [Sim], procs: ProcTable, config: Config, now: Date = Date()) -> [Sim] {
        guard config.idleShutdownMinutes > 0 else {
            s.simIdleSince = [:]
            return []
        }
        let booted = sims.filter(\.booted).map(\.udid)
        let users = procs.simUsers(booted)
        let apps = procs.simAppStarts(booted)
        let waiting = config.idleShutdownWhileWaiting ? waitingHolds(s) : [:]
        let held = s.heldSims.subtracting(waiting.keys)
        // A waiting xq run names the simulator in its arguments, and so may the shell or script that ran it
        let waiters = Set(s.waiting.flatMap { [$0.wrapperPid] + procs.ancestors(of: $0.wrapperPid) })
        var out: [Sim] = []
        var next: [String: Date] = [:]
        for sim in sims where sim.booted {
            // A few seconds of slack: ps gives whole seconds, and the job may launch the app just before it gives the simulator back.
            // For a loan whose job waits, what started before the job came in was its holder's, left behind
            let returned = [s.simReturned[sim.udid], waiting[sim.udid] ?? nil].compactMap { $0 }.max()
            let new = { (started: Date) in returned.map { started > $0.addingTimeInterval(5) } ?? true }
            let user = users[sim.udid, default: []].contains { p in
                if config.idleShutdownIgnoresIdb, p.command == "idb_companion" { return false }
                if waiting[sim.udid] != nil, waiters.contains(p.pid) { return false }
                return p.names.contains(where: config.watch.contains) || new(procs.started(p))
            }
            let busy = held.contains(sim.udid) || user || apps[sim.udid].map(new) == true
                || config.keepBooted.contains { $0.caseInsensitiveCompare(sim.udid) == .orderedSame }
            if busy { continue }
            let since = s.simIdleSince[sim.udid] ?? now
            if now.timeIntervalSince(since) >= Double(config.idleShutdownMinutes) * 60 {
                out.append(sim)
            } else {
                next[sim.udid] = since
            }
        }
        s.simIdleSince = next
        return out
    }

    /// Simulators that only waiting jobs hold, for idle shutdown (Config.idleShutdownWhileWaiting): one a waiting job
    /// named that nobody has been lent, and one lent (without a job) to a caller whose waiting job uses it as it is
    /// (Job.loans). Neither when a running job names it or uses it. The value is when the first such job came in, for
    /// a loan (what its holder started before then was left behind), and nil for a named one (the usual rule:
    /// State.simReturned)
    public static func waitingHolds(_ s: State) -> [String: Date?] {
        let running = Set(s.running.flatMap { $0.sims + $0.loans })
        var out: [String: Date?] = [:]
        for j in s.waiting {
            for u in j.sims where !running.contains(u) && !s.leases.contains(where: { $0.udid == u }) {
                if out[u] == nil { out[u] = .some(nil) }
            }
            for u in j.loans where !running.contains(u) && !j.sims.contains(u) {
                let leases = s.leases.filter { $0.udid == u }
                guard leases.count == 1, leases[0].jobId == nil, !leases[0].shutdown else { continue }
                let since = [out[u] ?? nil, j.created].compactMap { $0 }.min()
                out[u] = since
            }
        }
        return out
    }

    /// Why a simulator cannot be shut down by hand now (nil means it can): someone has it or a job asked for it (waiting jobs
    /// included), someone waits for it, or it is in keepBooted
    public static func shutdownBlocker(_ udid: String, state s: State, config: Config) -> String? {
        if let l = s.leases.first(where: { $0.udid == udid }) { return "it is lent to \(l.holder)" }
        if let j = s.jobs.first(where: { $0.sims.contains(udid) }) { return "#\(j.id) \(j.label) has it" }
        if let w = s.simWaits.first(where: { $0.udid == udid }) { return "#\(w.id) \(w.label) waits for it" }
        if config.keepBooted.contains(where: { $0.caseInsensitiveCompare(udid) == .orderedSame }) {
            return "it is kept booted (keepBooted in the config)"
        }
        return nil
    }

    /// Why a simulator cannot be lent (nil means it can)
    public static func simBlocker(_ udid: String, state s: State, procs: ProcTable, config: Config, sims: [Sim]) -> String? {
        if config.neverLends(udid) {
            return "this simulator is never lent (neverUse in the config)"
        }
        if let l = s.leases.first(where: { $0.udid == udid }) { return "lent to \(l.holder)" }
        let foreign = procs.foreign(watch: config.watch, managedRoots: managedRoots(s), waiters: waiters(s))
        if let p = Sims.usedBy(foreign, sims: sims)[udid] { return "in use by \(p.displayName) pid \(p.pid) outside xq" }
        return nil
    }

    /// Why the wait w cannot borrow its simulator now (nil means it can): the simulator is not free, someone waits
    /// for it first, or a job that needs it came earlier (jobs and waits share one counter: lower numbers came first)
    public static func simWaitBlocker(_ w: SimWait, state s: State, procs: ProcTable, config: Config, sims: [Sim],
                                      resources: () -> Resources = { Resources.current() }) -> String? {
        if let why = simBlocker(w.udid, state: s, procs: procs, config: config, sims: sims) { return why }
        if let first = s.simWaits.filter({ $0.udid == w.udid && $0.id < w.id }).min(by: { $0.id < $1.id }) {
            return "#\(first.id) \(first.label) waits for it first"
        }
        // A job that came earlier and needs it goes first, but only when the simulator is all it waits for: the head
        // of the queue that would start if it had it. Borrowing a free simulator never waits for a job that waits
        // for a slot, an admit or a hold
        if let head = s.waiting.first, head.sims.contains(w.udid), head.id < w.id {
            var free = s
            free.leases.removeAll { $0.udid == w.udid && $0.jobId != head.id }
            free.simWaits.removeAll { $0.udid == w.udid }
            if blocker(for: head.id, state: free, procs: procs, config: config, resources: resources) == nil {
                return "#\(head.id) \(head.label) (\(head.project)) needs it and is about to start"
            }
        }
        return nil
    }
}

extension Scheduler {
    /// Whether job id waits, itself or through the jobs it waits behind, for own (the job or turn the caller runs
    /// inside) or for one of loans (the caller's own): then waiting for it would never end while the caller runs
    public static func waitsOn(_ id: Int, own: Job?, loans: [Lease], state s: State, procs: ProcTable, config: Config,
                               resources: () -> Resources = { Resources.current() }) -> Bool {
        var seen: Set<Int> = []
        var current = id
        while seen.insert(current).inserted {
            guard s.waiting.contains(where: { $0.id == current }),
                  let b = blocker(for: current, state: s, procs: procs, config: config, resources: resources) else { return false }
            switch b {
            case .ahead(let j):
                if j.id == own?.id { return true }
                current = j.id
            case .sameProject(let j), .solo(let j):
                return j.id == own?.id
            case .full(let running, let foreign, _):
                // Only when nothing but own holds the slots
                guard let own else { return false }
                return foreign.isEmpty && !running.isEmpty && running.allSatisfy { $0.id == own.id }
            case .simLeased(let l):
                return (own.map { l.jobId == $0.id } ?? false) || loans.contains(l)
            default:
                return false
            }
        }
        return false
    }
}
