import Foundation
import os

/// Waiting for a turn (shared by xq run, xq take and the MCP tool take), and turns taken without a command.
///
/// A take is a job with no command. While it waits, its wrapperPid is the process that waits for it (xq take, or the
/// MCP server, which keeps it moving between tool calls too), so a waiter that dies leaves nothing behind. When it
/// starts, wrapperPid becomes its owner (the shell or the agent that took it): the slot and the simulators stay taken
/// until the take is given back, the owner exits, or `until` passes. Commands run under the owner of a take made with
/// xq take are inside the turn: an `xq run` there starts at once, and an xcodebuild there is not counted again as
/// running outside xq. A take made through the MCP server (agentTake) is different: its owner is the agent's process,
/// which may run several agents at once (subagents), so only an `xq run` started with XQ_JOB_ID set to the take's
/// number is inside it (Job.inside)
public enum Turn {
    public enum Result: Equatable, Sendable {
        /// The job runs (it started now, or it already ran)
        case started(Job)
        case waiting(Scheduler.Blocker)
        /// The job is no longer in the queue (withdrawn, cancelled or given back)
        case gone
    }

    /// For a take: who holds the turn once it starts, and for how long
    public struct Hold: Equatable, Sendable {
        public var owner: Int32
        public var minutes: Int

        public init(owner: Int32, minutes: Int) {
            self.owner = owner
            self.minutes = minutes
        }
    }

    /// One look at the queue for a waiting job: starts it if it may (marks it running and lends its simulators).
    /// A policy script is asked before taking the lock, so a slow one never blocks anyone else. Returns why the
    /// script failed too, if it did (the built-in rule decides then)
    public static func step(_ id: Int, sims: [Sim], take: Hold? = nil) async throws -> (result: Result, policyError: String?) {
        // CPU time actually used is measured alongside ps, before taking the lock
        async let measuring = Resources.sampled()
        // No list from ps says nothing about what runs: wait for one rather than start a job beside an xcodebuild
        let procs = try await ProcTable.answered()
        let machine = await measuring
        let cfg = Store.config()
        var decision: Policy.Decision?
        var policyError: String?
        // A job that is admitted or held does not need the script's answer
        if Policy.isCustom(cfg) {
            let pre = Store.readState()
            if let job = pre.jobs.first(where: { $0.id == id }), job.phase == .waiting, job.decision == nil {
                let builtin = Scheduler.builtinRule(for: job, state: pre, procs: procs, config: cfg, resources: machine)
                let ctx = Policy.context(job: job, state: pre, procs: procs, config: cfg, resources: machine, builtin: builtin)
                switch await Policy.decide(config: cfg, context: ctx) {
                case .decided(let d): decision = d
                case .failed(let why): policyError = why
                case .builtin: break
                }
            }
        }
        let policyName = Policy.name(cfg)
        let (result, fresh) = try Store.update { s -> (Result, Bool) in
            Scheduler.tidy(&s, procs: procs)
            let wasWaiting = s.jobs.contains { $0.id == id && $0.phase == .waiting }
            let r = advance(id, in: &s, procs: procs, config: cfg, resources: machine, policy: decision,
                            policyName: policyName, sims: sims, take: take)
            return (r, wasWaiting)
        }
        if case .started(let job) = result, fresh {
            // A policy that says "wait" is still overruled while a slot is free
            let how = job.decision.map(\.text)
                ?? decision.map { "the policy said \($0.allow ? "allow" : "wait")" + ($0.reason.isEmpty ? "" : ": \($0.reason)") }
                ?? "built-in rule"
            Log.queue.notice("""
                started #\(id, privacy: .public) \(job.label, privacy: .public) with policy \(policyName, privacy: .public) \
                (\(how, privacy: .public))\(job.isTake ? ", a take held by pid \(job.wrapperPid)" : "", privacy: .public)
                """)
        }
        return (result, policyError)
    }

    /// The part of step under the lock: start the job if nothing stops it. A take passes to its owner and gets its
    /// time limit
    static func advance(_ id: Int, in s: inout State, procs: ProcTable, config: Config, resources: Resources,
                        policy: Policy.Decision?, policyName: String, sims: [Sim], take: Hold?, now: Date = Date()) -> Result {
        guard let job = s.jobs.first(where: { $0.id == id }) else { return .gone }
        if job.phase == .running { return .started(job) }
        let (blocker, rule) = Scheduler.admission(for: id, state: s, procs: procs, config: config, resources: { resources },
                                                  policy: policy, now: now)
        if let b = blocker {
            Scheduler.note(b, for: id, in: &s, now: now)
            return .waiting(b)
        }
        // An auto-admit rule let it in: recorded as its admit, so that status, the history and wait_for_admit say so
        if let rule {
            s.decide(id, rule.decision(at: now))
            Log.queue.notice("""
                admitted #\(id, privacy: .public) \(job.label, privacy: .public) (rule: \(rule.rule.title, privacy: .public)): \
                \(rule.reason, privacy: .public)
                """)
        }
        Scheduler.start(id, in: &s, sims: sims, now: now)
        guard let i = s.jobs.firstIndex(where: { $0.id == id }) else { return .gone }
        s.jobs[i].policy = policyName + (rule.map { " (rule: \($0.rule.title))" } ?? (job.admitted ? " (admitted)" : ""))
        if let take, job.isTake {
            s.jobs[i].wrapperPid = take.owner
            s.jobs[i].until = now.addingTimeInterval(Double(take.minutes) * 60)
        }
        return .started(s.jobs[i])
    }

    // MARK: Takes

    /// Queue a take. waiter: the process that waits for it and moves it along with step. agent: made by the MCP tool take
    /// loans: simulators lent to the caller that the turn uses as they are (Job.loans)
    public static func enqueue(label: String, cwd: String, sims: [String], waiter: Int32, agent: Bool = false,
                               allSims: Bool = false, loans: [String] = [], notes: [Job.Note] = []) throws -> Job {
        let job = try Store.update { s -> Job in
            let id = s.nextId
            s.nextId += 1
            var job = Job(id: id, label: label, cwd: cwd, argv: [], wrapperPid: waiter, sims: sims)
            job.agentTake = agent
            job.allSims = allSims
            job.loans = loans
            job.notes = notes
            s.jobs.append(job)
            return job
        }
        Log.queue.info("""
            enqueued #\(job.id, privacy: .public) \(label, privacy: .public) in \(cwd, privacy: .public): a take\
            \(sims.isEmpty ? "" : ", simulators " + sims.joined(separator: ", "), privacy: .public)
            """)
        return job
    }

    /// The takes of one owner: the running ones it holds, and the waiting ones its waiter moves along
    public static func takes(owner: Int32, waiter: Int32, in s: State) -> [Job] {
        s.jobs.filter { $0.isTake && ($0.phase == .running ? $0.wrapperPid == owner : $0.wrapperPid == waiter) }
    }

    /// The running take that pid is inside: one made with xq take whose owner is pid or one of pid's ancestors.
    /// Never an MCP take: the agent's process above pid may be running other agents too
    public static func enclosing(_ pid: Int32, state s: State, procs: ProcTable) -> Job? {
        let up = Set(procs.ancestors(of: pid))
        return s.running.first { $0.isTake && !$0.agentTake && up.contains($0.wrapperPid) }
    }

    /// The running job or turn that pid runs inside, so that pid never waits for it: the one XQ_JOB_ID names, or one
    /// whose xq run (a take's owner, or an xq run inside a take) is pid or above it. An MCP take's owner is not
    /// counted (the agent's process may run other agents too): only XQ_JOB_ID or an xq run inside it
    public static func inside(_ pid: Int32, jobId: Int?, state s: State, procs: ProcTable) -> Job? {
        if let jobId, let j = s.running.first(where: { $0.id == jobId }) { return j }
        let up = Set(procs.ancestors(of: pid))
        return s.running.first { $0.roots.contains(where: up.contains) }
    }

    /// Loans of simulators (without a job) that are pid's: borrowing one of them again would wait for a loan that ends
    /// only after pid does. The one XQ_JOB_ID names (jobId), and those whose owner (xq sim take --owner) or taker
    /// (the shell that ran xq sim take) is pid or above it. An agent's loan (sim_take) only by its number: the
    /// agent's process may run other agents too
    public static func loansAbove(_ pid: Int32, jobId: Int? = nil, state s: State, procs: ProcTable) -> [Lease] {
        let up = Set(procs.ancestors(of: pid))
        return s.leases.filter { l in
            guard l.jobId == nil else { return false }
            if let jobId, l.id == jobId { return true }
            return !l.agent && [l.ownerPid, l.taker].contains { $0.map(up.contains) == true }
        }
    }

    /// Leaves out the simulators already lent to pid or a process above it (loansAbove): a turn uses them as they
    /// are. Returns the rest, the ones left out (Job.loans), and a simHeld note for each one left out
    public static func withoutLoansAbove(_ sims: [Sim], pid: Int32, jobId: Int? = nil, state s: State,
                                         procs: ProcTable) -> (sims: [Sim], loans: [String], notes: [Job.Note]) {
        let mine = loansAbove(pid, jobId: jobId, state: s, procs: procs).filter { l in sims.contains { $0.udid == l.udid } }
        let notes = mine.map { Job.Note.held($0, by: "turn") }
        return (sims.filter { s in !mine.contains { $0.udid == s.udid } }, mine.map(\.udid), notes)
    }

    /// Running MCP takes whose owner (an agent's process) is above pid: pid may belong to one of their agents
    public static func agentTakes(above pid: Int32, state s: State, procs: ProcTable) -> [Job] {
        let up = Set(procs.ancestors(of: pid))
        return s.running.filter { $0.isTake && $0.agentTake && up.contains($0.wrapperPid) }
    }

    /// Give a take back, running or waiting: it leaves the queue and its simulators are returned
    @discardableResult
    public static func give(_ id: Int, by: String, now: Date = Date()) throws -> Job {
        let found: Job? = try Store.update { s in
            guard let j = s.jobs.first(where: { $0.id == id }), j.isTake else { return nil }
            Scheduler.finish(id, status: j.phase == .running ? 0 : nil, in: &s, now: now)
            return j
        }
        guard let job = found else {
            let exists = Store.readState().jobs.contains { $0.id == id }
            throw XQError.usage(exists ? "#\(id) runs a command, so it ends with its command (to stop it: xq cancel \(id))"
                                       : Control.missing(id, in: Store.readState()))
        }
        Log.queue.notice("#\(id, privacy: .public) \(job.label, privacy: .public) was given back (\(by, privacy: .public))")
        return job
    }

    /// Boots the simulators of a job that are shut down, and the loans it uses as they are (Job.loans: the idle
    /// shutdown may have shut them down while it waited). Returns the job's simulators as they are now (name, OS)
    public static func bootSims(of job: Job) async -> [Sim] {
        guard !job.sims.isEmpty || !job.loans.isEmpty else { return [] }
        let xcode = try? await Xcodes.resolve()
        let all = await Sims.list(xcode: xcode)
        for u in (job.allSims ? [] : job.sims) + job.loans {
            if let s = all.first(where: { $0.udid == u }), !s.booted { await Sims.boot(u, xcode: xcode) }
        }
        return job.sims.compactMap { u in all.first { $0.udid == u } }
    }

    /// The owner of a take made through the MCP server: the agent's process that started the server (its parent), so
    /// that the turn ends when it exits. The server itself if it has no parent left. Several agents may share that
    /// process, so it does not tell which of them holds a turn (see Job.agentTake)
    public static var agentOwner: Int32 {
        let p = getppid()
        return p > 1 ? p : getpid()
    }
}
