import Foundation
import os

/// Borrowing a simulator without a job (xq sim take, the MCP tool sim_take), with the same rules as a take: a wait
/// gets a number and keeps its place in the simulator's own line until it is lent, given up, or its waiter exits.
/// The lease then keeps the number, and ends when it is given back, when its owner exits, or after its minutes.
///
/// The line is per simulator and apart from the queue of jobs, so borrowing a free simulator never waits for builds
/// that wait for a slot. Between the two, who came first goes first (Scheduler.simWaitBlocker, Blocker.simWaited):
/// jobs and waits take their numbers from one counter, so the lower number came first. A wait that would boot a
/// shut-down simulator also needs room, as a job beyond slots does (Scheduler.bootBlocker)
public enum Lending {
    public enum Step: Equatable, Sendable {
        /// Lent now, or earlier
        case lent(Lease)
        /// Not yet: why (the simulator is not free, or someone goes first)
        case waiting(String)
        /// The simulator is free and its turn has come, but booting it waits for room: the policy, an admit under the
        /// agent policy, the ramp-up pause or the machine
        case room(Scheduler.Blocker)
        /// Neither waiting nor lent any more (given up, or the lease was returned or ran out)
        case gone

        /// Why a wait still waits, in the words every place uses (xq status, xq sim take, the menu, the MCP tools):
        /// a blocker kind as for a job ("simulator" while the simulator is not free or someone goes first), and the
        /// reason. nil once it is lent or gone
        public var why: (kind: String, text: String)? {
            switch self {
            case .waiting(let why): ("simulator", why)
            case .room(let b): (b.kind, "booting it waits for room: \(b.text)")
            case .lent, .gone: nil
            }
        }
    }

    /// Get in line for sim. waiter: the process that waits and moves it along with step (its exit drops the wait).
    /// owner: the lease's owner once lent
    /// boots: the simulator is booted once lent (then booting it needs room)
    public static func enqueue(_ sim: Sim, label: String, minutes: Int, owner: Int32?, waiter: Int32, agent: Bool = false,
                               taker: Int32? = nil, boots: Bool = true, now: Date = Date()) throws -> SimWait {
        let w = try Store.update { s -> SimWait in
            let w = SimWait(id: s.nextId, udid: sim.udid, name: sim.name, label: label, waiter: waiter, owner: owner,
                            minutes: minutes, since: now, agent: agent, taker: taker, boots: boots)
            s.nextId += 1
            s.simWaits.append(w)
            return w
        }
        Log.sims.notice("#\(w.id, privacy: .public) \(label, privacy: .public) waits to borrow \(sim.name, privacy: .public) (\(sim.udid, privacy: .public))")
        return w
    }

    /// Why wait w cannot have its simulator now (nil means it can): .waiting or .room. policy: what a script said about
    /// booting it (Lending.look asks before taking the lock)
    public static func blocker(_ w: SimWait, state s: State, procs: ProcTable, config: Config, sims: [Sim],
                               resources: () -> Resources = { Resources.current() }, policy: Policy.Decision? = nil,
                               now: Date = Date()) -> Step? {
        admission(w, state: s, procs: procs, config: config, sims: sims, resources: resources, policy: policy, now: now).step
    }

    /// blocker, and the auto-admit rule that lets it boot its simulator under the agent policy (nil when none was needed)
    static func admission(_ w: SimWait, state s: State, procs: ProcTable, config: Config, sims: [Sim],
                          resources: () -> Resources, policy: Policy.Decision?, now: Date) -> (step: Step?, rule: AutoAdmit.Match?) {
        if let why = Scheduler.simWaitBlocker(w, state: s, procs: procs, config: config, sims: sims, resources: resources) {
            return (.waiting(why), nil)
        }
        let (b, rule) = Scheduler.bootAdmission(w, state: s, procs: procs, config: config, sims: sims, resources: resources,
                                                policy: policy, now: now)
        return (b.map(Step.room), rule)
    }

    /// Lend wait id its simulator if it may have it now. policy: what a script said about booting it
    public static func step(_ id: Int, procs: ProcTable, config: Config, sims: [Sim],
                            resources: () -> Resources = { Resources.current() }, policy: Policy.Decision? = nil,
                            now: Date = Date()) throws -> Step {
        let (step, new) = try Store.update { s -> (Step, Bool) in
            Scheduler.tidy(&s, procs: procs, now: now)
            if let l = s.leases.first(where: { $0.id == id }) { return (.lent(l), false) }
            guard let w = s.simWaits.first(where: { $0.id == id }) else { return (.gone, false) }
            let (blocker, rule) = admission(w, state: s, procs: procs, config: config, sims: sims, resources: resources,
                                            policy: policy, now: now)
            if let b = blocker {
                // The first time it waits for an agent, remember when, so that agentTimeoutSeconds counts from then
                if case .room(.awaitingAgent) = b, let i = s.simWaits.firstIndex(where: { $0.id == id }),
                   s.simWaits[i].agentWaitSince == nil {
                    s.simWaits[i].agentWaitSince = now
                }
                return (b, false)
            }
            var l = Lease(udid: w.udid, name: w.name, label: w.label, until: now.addingTimeInterval(Double(w.minutes) * 60),
                          since: now, ownerPid: w.owner, id: w.id, agent: w.agent, taker: w.taker,
                          boot: Scheduler.boots(w, sims: sims))
            // The admit that let it boot, by someone or by an auto-admit rule
            if l.boot { l.decision = w.decision ?? rule?.decision(at: now) }
            s.simWaits.removeAll { $0.id == id }
            s.leases.append(l)
            return (.lent(l), true)
        }
        if new, case .lent(let l) = step {
            Log.sims.notice("""
                lent \(l.name, privacy: .public) (\(l.udid, privacy: .public)) to #\(id, privacy: .public) \
                \(l.label, privacy: .public) for \(Int(((l.until ?? now).timeIntervalSince(now) / 60).rounded()), privacy: .public) min\
                \(l.ownerPid.map { ", owner pid \($0)" } ?? "", privacy: .public)\
                \(l.boot ? ", to boot it with policy \(Policy.name(config))" : "", privacy: .public)\
                \(l.decision.map { " (\($0.text))" } ?? "", privacy: .public)
                """)
        }
        return step
    }

    /// One look at wait id with fresh facts: the process table, the machine, the config and whether its simulator is
    /// booted. A policy script is asked about booting it before taking the lock, so a slow one never blocks anyone
    /// else. Returns why the script failed too, if it did (the built-in rule decides then)
    public static func look(_ id: Int) async throws -> (step: Step, policyError: String?) {
        async let measuring = Resources.sampled()
        async let listing = Sims.list()
        // No list from ps says nothing about who uses the simulator: wait for one rather than lend it
        let procs = try await ProcTable.answered()
        let machine = await measuring
        let sims = await listing
        let config = Store.config()
        var decision: Policy.Decision?
        var policyError: String?
        if Policy.isCustom(config) {
            let pre = Store.readState()
            if let w = pre.simWaits.first(where: { $0.id == id }), !w.admitted, Scheduler.boots(w, sims: sims),
               Scheduler.simWaitBlocker(w, state: pre, procs: procs, config: config, sims: sims, resources: { machine }) == nil {
                let builtin = Scheduler.builtinBootRule(for: w, state: pre, procs: procs, config: config, sims: sims, resources: machine)
                let ctx = Policy.context(boot: w, state: pre, procs: procs, config: config, resources: machine, builtin: builtin)
                switch await Policy.decide(config: config, context: ctx) {
                case .decided(let d): decision = d
                case .failed(let why): policyError = why
                case .builtin: break
                }
            }
        }
        let step = try step(id, procs: procs, config: config, sims: sims, resources: { machine }, policy: decision)
        return (step, policyError)
    }

    /// Give up number id: drop the wait, or, if it was lent in the meantime, the loan it became (whoever gave it up
    /// meant to free the simulator). It is remembered as withdrawn, so that its waiter does not get in line again
    /// (wasWithdrawn). Returns the wait (or the loan as it waited), nil if it was neither. by: who did it, for the log
    @discardableResult
    public static func cancel(_ id: Int, by: String) throws -> SimWait? {
        let w = try Store.update { s -> SimWait? in
            var found = s.simWaits.first { $0.id == id }
            if found == nil, let l = s.leases.first(where: { $0.id == id }) {
                found = SimWait(id: id, udid: l.udid, name: l.name, label: l.label, waiter: 0, owner: l.ownerPid,
                                minutes: 0, since: l.since, agent: l.agent)
                s.leases.removeAll { $0.id == id }
            }
            guard let w = found else { return nil }
            s.simWaits.removeAll { $0.id == id }
            s.withdrawn = Array((s.withdrawn + [id]).suffix(State.withdrawnLimit))
            return w
        }
        if let w {
            Log.sims.notice("""
                withdrew #\(w.id, privacy: .public) \(w.label, privacy: .public), waiting for \(w.name, privacy: .public) \
                (\(by, privacy: .public))
                """)
        }
        return w
    }

    /// Whether number id was given up on purpose (cancel), rather than lost when an older xq rewrote the state
    public static func wasWithdrawn(_ id: Int) -> Bool { Store.readState().withdrawn.contains(id) }

    /// The place of a wait in its simulator's line, and how many wait there
    public static func place(of w: SimWait, in s: State) -> (place: Int, of: Int) {
        let line = s.simWaits.filter { $0.udid == w.udid }
        let ahead = line.filter { $0.id < w.id }.count
        return (ahead + 1, line.count)
    }

    /// Who waits for a simulator, in order
    public static func line(for udid: String, in s: State) -> [SimWait] {
        s.simWaits.filter { $0.udid == udid }.sorted { $0.id < $1.id }
    }
}

// MARK: - Loans and the jobs that use them

extension State {
    /// The simulator loans without a job (xq sim take, the MCP tool sim_take), in the order they were lent. Not the
    /// leases of jobs, and not the ones xq holds while it shuts a simulator down
    public var loans: [Lease] { leases.filter { $0.jobId == nil && !$0.shutdown } }

    /// Whether job uses loan, so that the two are one piece of work (one test run, for example) under two numbers:
    /// - the job uses it as it is (Job.loans, note simHeld): the loan was the caller's when the job came in;
    /// - or it was borrowed inside the running job (xq sim take in the job's script, or in the shell that holds a
    ///   turn), and is kept for it: its owner is the job's xq run, or the turn's owner.
    /// A loan made after the job came in is not the one the job found, and an agent's turn is owned by a process
    /// that may run other agents too, so neither counts
    public func uses(_ job: Job, _ loan: Lease) -> Bool {
        guard loan.jobId == nil, !loan.shutdown else { return false }
        if job.loans.contains(loan.udid), loan.since <= job.created { return true }
        guard job.phase == .running, !job.agentTake, let started = job.started else { return false }
        return loan.ownerPid == job.wrapperPid && loan.since >= started
    }

    /// The loans job uses (uses)
    public func loans(usedBy job: Job) -> [Lease] { loans.filter { uses(job, $0) } }

    /// The jobs that use loan (uses): running ones first, then waiting ones in queue order
    public func users(of loan: Lease) -> [Job] { (running + waiting).filter { uses($0, loan) } }
}
