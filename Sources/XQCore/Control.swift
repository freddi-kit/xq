import Foundation
import os

/// Steering the queue: admit, hold, release, front and cancel jobs, and lend or return simulators by hand.
/// The command line, the menu bar app and the MCP server (xq mcp) all use these, so they behave the same.
/// Each one changes the state only inside Store.update and does nothing slow while holding the lock
public enum Control {
    /// Let a waiting job past the room check (the policy, maxSlots, ramp-up and the machine).
    /// Queue order, the same DerivedData, simulator leases and --solo still apply. It replaces a hold
    @discardableResult
    public static func admit(_ id: Int, reason: String?, by: String) throws -> Job {
        let reason = reason.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let job = try decide(id, Job.Decision(kind: .admit, reason: reason, by: by)) { s, job in
            // An admit would not start it anyway: refuse, so that nobody thinks it is about to start
            if let l = lentSim(of: job, in: s) {
                throw XQError.sim("""
                    #\(job.id) \(job.label) uses \(l.name), which is lent to \(l.label). \
                    Admit it once the simulator is free (see xq sim list).
                    """)
            }
        }
        Log.queue.notice("""
            admitted #\(id, privacy: .public) \(job.label, privacy: .public) (\(by, privacy: .public))\
            \(reason.map { ": " + $0 } ?? "", privacy: .public)
            """)
        return job
    }

    /// Keep a waiting job waiting with this reason until it is admitted or released. Jobs behind it wait too
    @discardableResult
    public static func hold(_ id: Int, reason: String, by: String) throws -> Job {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { throw XQError.usage("give a reason for the hold (it is shown to whoever waits)") }
        let job = try decide(id, Job.Decision(kind: .hold, reason: reason, by: by))
        Log.queue.notice("held #\(id, privacy: .public) \(job.label, privacy: .public) (\(by, privacy: .public)): \(reason, privacy: .public)")
        return job
    }

    /// Clear an admit or a hold: the policy decides again
    @discardableResult
    public static func release(_ id: Int, by: String) throws -> Job {
        guard let before = Store.readState().jobs.first(where: { $0.id == id }), before.phase == .waiting else {
            throw notWaiting(id)
        }
        guard before.decision != nil else { throw XQError.usage("#\(id) is neither admitted nor held") }
        let job = try decide(id, nil)
        Log.queue.notice("released #\(id, privacy: .public) \(job.label, privacy: .public) (\(by, privacy: .public))")
        return job
    }

    /// Move a waiting job to the front of the queue
    @discardableResult
    public static func front(_ id: Int, by: String) throws -> Job {
        let job: Job? = try Store.update { s in
            guard s.moveToFront(id) else { return nil }
            return s.jobs.first { $0.id == id }
        }
        guard let job else { throw notWaiting(id) }
        Log.queue.notice("moved #\(id, privacy: .public) \(job.label, privacy: .public) to the front (\(by, privacy: .public))")
        return job
    }

    /// Stop a running job or withdraw a waiting one: SIGTERM to its xq run, which forwards it to the command
    /// (a waiting xq run withdraws the job and exits). A take is taken back without a signal
    @discardableResult
    public static func cancel(_ id: Int, by: String) throws -> Job {
        // A take runs no command, and its pid is the owner (a shell or an agent): nothing is signalled
        if let take = Store.readState().jobs.first(where: { $0.id == id && $0.isTake }) {
            try Store.update { s in Scheduler.finish(id, status: nil, in: &s) }
            Log.queue.notice("cancel #\(id, privacy: .public) \(take.label, privacy: .public) (\(by, privacy: .public)): took the turn back")
            return take
        }
        let job = try ownedJob(id)
        guard Darwin.kill(job.wrapperPid, SIGTERM) == 0 else {
            throw XQError.io("cannot signal xq run pid \(job.wrapperPid) of #\(id): \(String(cString: strerror(errno)))")
        }
        Log.queue.notice("""
            cancel #\(id, privacy: .public) \(job.label, privacy: .public) (\(by, privacy: .public)): \
            sent SIGTERM to xq run pid \(job.wrapperPid, privacy: .public)
            """)
        return job
    }

    /// The job, once its xq run is known to be alive: the pid exists and started before the job was queued. A pid
    /// that a newer process took over after xq run ended started later, and gets no signal. A job whose xq run is
    /// gone is removed from the queue instead (as tidy would), and the error says so
    public static func ownedJob(_ id: Int, now: Date = Date()) throws -> Job {
        guard let job = Store.readState().jobs.first(where: { $0.id == id }) else {
            throw XQError.usage("#\(id) does not exist (see xq status)")
        }
        if let started = ProcTable.startTime(of: job.wrapperPid), runsJob(job, started: started) { return job }
        let why = ProcTable.startTime(of: job.wrapperPid) == nil ? "is gone" : "is gone and its pid now belongs to another process"
        try Store.update { s in
            guard let j = s.jobs.first(where: { $0.id == id }) else { return }
            s.record(j, status: j.phase == .running ? -1 : nil, at: now)
            s.jobs.removeAll { $0.id == id }
            s.leases.removeAll { $0.jobId == id }
        }
        Log.tidy.notice("""
            removed #\(id, privacy: .public) \(job.label, privacy: .public): xq run pid \(job.wrapperPid, privacy: .public) \
            \(why, privacy: .public), so nothing was signalled
            """)
        throw XQError.usage("#\(id) \(job.label): its xq run (pid \(job.wrapperPid)) \(why). Nothing was signalled; the job was removed from the queue.")
    }

    /// Whether a process that started at this time can be the job's xq run (which queued the job after it started)
    static func runsJob(_ job: Job, started: Date) -> Bool {
        started <= job.created.addingTimeInterval(1)
    }

    /// check runs under the state lock before the decision is written, and may refuse it by throwing
    private static func decide(_ id: Int, _ decision: Job.Decision?,
                               check: (State, Job) throws -> Void = { _, _ in }) throws -> Job {
        let job: Job? = try Store.update { s in
            guard let before = s.jobs.first(where: { $0.id == id }), before.phase == .waiting else { return nil }
            try check(s, before)
            guard s.decide(id, decision) else { return nil }
            return s.jobs.first { $0.id == id }
        }
        guard let job else { throw notWaiting(id) }
        return job
    }

    /// A simulator the job borrows that is lent to someone else right now (an admit is refused while one is).
    /// Leases that have run out, whose owner process is gone or whose job is gone do not count
    public static func lentSim(of job: Job, in s: State, now: Date = Date()) -> Lease? {
        s.leases.first { l in
            guard job.sims.contains(l.udid), l.jobId != job.id else { return false }
            if let until = l.until, until <= now { return false }
            if let pid = l.ownerPid, Darwin.kill(pid, 0) != 0, errno == ESRCH { return false }
            if let j = l.jobId, !s.jobs.contains(where: { $0.id == j }) { return false }
            return true
        }
    }

    static func notWaiting(_ id: Int) -> XQError {
        let running = Store.readState().jobs.contains { $0.id == id && $0.phase == .running }
        return XQError.usage(running ? "#\(id) is already running" : "#\(id) is not waiting (see xq status)")
    }

    // MARK: Simulators

    /// Lend a simulator if nobody else has it. Returns why it cannot be lent, or nil once the lease is written.
    /// minutes: the lease ends after this long. owner: the lease also ends when this process exits
    public static func lend(_ sim: Sim, label: String, minutes: Int, owner: Int32?, sims: [Sim], procs: ProcTable,
                            config: Config, now: Date = Date()) throws -> String? {
        try Store.update { s in
            Scheduler.tidy(&s, procs: procs, now: now)
            if let why = Scheduler.simBlocker(sim.udid, state: s, procs: procs, config: config, sims: sims) { return why }
            s.leases.append(Lease(udid: sim.udid, name: sim.name, label: label, until: now.addingTimeInterval(Double(minutes) * 60),
                                  since: now, ownerPid: owner))
            return nil
        }
    }

    /// Leases that `key` names: a UDID or its first characters, or a simulator name
    public static func leases(matching key: String, in s: State) -> [Lease] {
        s.leases.filter { $0.udid.lowercased().hasPrefix(key.lowercased()) || $0.name == key }
    }

    /// Return borrowed simulators. A simulator that a job borrowed (xq run --sim) is returned only with force
    public static func give(_ key: String, force: Bool) throws -> [Lease] {
        let hits = leases(matching: key, in: Store.readState())
        guard !hits.isEmpty else { throw XQError.sim("\(key) is not borrowed") }
        if !force, let l = hits.first(where: { $0.jobId != nil }) {
            throw XQError.sim("\(l.name) is borrowed by the job \(l.label)")
        }
        try Store.update { s in s.leases.removeAll { l in hits.contains { $0.udid == l.udid } } }
        for l in hits {
            Log.sims.notice("returned \(l.name, privacy: .public) (\(l.udid, privacy: .public)), lent to \(l.label, privacy: .public)")
        }
        return hits
    }
}
