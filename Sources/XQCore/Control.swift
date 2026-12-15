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
                    #\(job.id) \(job.label) uses \(l.name), which is lent to \(l.holder). \
                    Admit it once the simulator is free (see xq sim list).
                    """)
            }
            if let w = s.simWaits.first(where: { job.sims.contains($0.udid) && $0.id < job.id }) {
                throw XQError.sim("""
                    #\(job.id) \(job.label) uses \(w.name), which #\(w.id) \(w.label) waits for first. \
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

    /// Let a wait to borrow a simulator (xq sim take, the MCP tool sim_take) boot it without the room check (the
    /// policy, an agent's admit, ramp-up and the machine). Its line and the jobs that came first still go first, so it
    /// is refused while the simulator is lent or someone waits for it first, as an admit of a job is
    @discardableResult
    public static func admitSim(_ id: Int, reason: String?, by: String) throws -> SimWait {
        let reason = reason.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let w = try Store.update { s -> SimWait in
            guard let i = s.simWaits.firstIndex(where: { $0.id == id }) else { throw XQError.usage(missing(id, in: s)) }
            let w = s.simWaits[i]
            if let l = s.leases.first(where: { $0.udid == w.udid }) {
                throw XQError.sim("#\(id) \(w.label) waits for \(w.name), which is lent to \(l.holder). Admit it once the simulator is free (see xq sim list).")
            }
            if let first = s.simWaits.first(where: { $0.udid == w.udid && $0.id < id }) {
                throw XQError.sim("#\(id) \(w.label) waits for \(w.name), which #\(first.id) \(first.label) waits for first. Admit it once the simulator is free (see xq sim list).")
            }
            s.simWaits[i].decision = Job.Decision(kind: .admit, reason: reason, by: by)
            return s.simWaits[i]
        }
        Log.sims.notice("""
            admitted #\(id, privacy: .public) \(w.label, privacy: .public), waiting for \(w.name, privacy: .public) \
            (\(by, privacy: .public))\(reason.map { ": " + $0 } ?? "", privacy: .public)
            """)
        return w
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
            throw XQError.usage(missing(id, in: Store.readState()))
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
        let st = Store.readState()
        if st.jobs.contains(where: { $0.id == id && $0.phase == .running }) { return XQError.usage("#\(id) is already running") }
        return XQError.usage(missing(id, in: st))
    }

    /// Why number id names no job in the queue: a simulator's wait or loan (numbers come from one counter), a job
    /// that has ended, or nothing
    public static func missing(_ id: Int, in s: State) -> String {
        if let w = s.simWaits.first(where: { $0.id == id }) {
            return "#\(id) is \(w.label), waiting for the simulator \(w.name), not a job (admit it with xq admit \(id) or admit, or withdraw it with xq sim give \(id) or sim_give)"
        }
        if let l = s.leases.first(where: { $0.id == id }) {
            return "#\(id) is the loan of the simulator \(l.name) to \(l.label), not a job (return it with xq sim give \(id) or sim_give)"
        }
        if let d = s.history.last(where: { $0.id == id }) {
            return "#\(id) \(d.label) has already ended: \(Format.status(d.status)) (see xq history)"
        }
        return "#\(id) is not in the queue (see xq status)"
    }

    /// What number id names when it is a job, a turn or an ended job, for a command that gives back simulators (xq sim
    /// give, the MCP tools sim_give and sim_take): what it is and which command takes it. nil when no job has or had it
    public static func notALoan(_ id: Int, in s: State) -> String? {
        if let j = s.jobs.first(where: { $0.id == id }) {
            if j.isTake {
                return "#\(id) \(j.label) is a turn, not a simulator loan: give it back with xq give \(id) (or the MCP tool give)"
            }
            return "#\(id) \(j.label) is a job, not a simulator loan: its simulators are returned when it ends "
                + "(to stop it: xq cancel \(id), or the MCP tool cancel)"
        }
        if let d = s.history.last(where: { $0.id == id }) {
            return "#\(id) \(d.label) was a job, not a simulator loan, and has already ended: \(Format.status(d.status)) (see xq history)"
        }
        return nil
    }

    // MARK: Simulators

    /// Set maxBootedSimulators in the config in use (nil or 0: no limit). by: who did it, for the log
    public static func setMaxBootedSimulators(_ n: Int?, by: String) throws {
        let n = n.flatMap { $0 > 0 ? $0 : nil }
        try Store.setConfigValue("maxBootedSimulators", n)
        Log.sims.notice("""
            maxBootedSimulators: \(n.map(String.init) ?? "no limit", privacy: .public) \
            (\(by, privacy: .public), config \(Store.activeConfig.name, privacy: .public))
            """)
    }

    /// Leases that `key` names: a number (#13), a simulator name, a UDID, or the first characters of a UDID (at
    /// least 4, naming one simulator, as Sims.resolve takes them). A number names only that loan: a short bare number
    /// is never taken for the start of a UDID
    public static func leases(matching key: String, in s: State) -> [Lease] {
        if let n = number(key, in: s) { return s.leases.filter { $0.id == n } }
        if key.hasPrefix("#") || (Int(key) != nil && key.count < 4) { return [] }
        let named = s.leases.filter { $0.name == key || $0.udid.caseInsensitiveCompare(key) == .orderedSame }
        if !named.isEmpty { return named }
        guard key.count >= 4 else { return [] }
        let prefixed = s.leases.filter { $0.udid.lowercased().hasPrefix(key.lowercased()) }
        return Set(prefixed.map(\.udid)).count == 1 ? prefixed : []
    }

    /// Waits that `key` names, as leases(matching:) does
    static func waits(matching key: String, in s: State) -> [SimWait] {
        if let n = number(key, in: s) { return s.simWaits.filter { $0.id == n } }
        if key.hasPrefix("#") || (Int(key) != nil && key.count < 4) { return [] }
        let named = s.simWaits.filter { $0.name == key || $0.udid.caseInsensitiveCompare(key) == .orderedSame }
        if !named.isEmpty { return named }
        guard key.count >= 4 else { return [] }
        let prefixed = s.simWaits.filter { $0.udid.lowercased().hasPrefix(key.lowercased()) }
        return Set(prefixed.map(\.udid)).count == 1 ? prefixed : []
    }

    /// The number that key names, if it is one: "#13", or "13" when a wait or a loan has that number (a longer bare
    /// number could also be the first characters of a UDID)
    static func number(_ key: String, in s: State) -> Int? {
        if key.hasPrefix("#") { return Int(key.dropFirst()) }
        guard let n = Int(key) else { return nil }
        return s.simWaits.contains { $0.id == n } || s.leases.contains { $0.id == n } ? n : nil
    }

    /// Why a simulator was not given back
    public enum GiveRefusal: Error, CustomStringConvertible, Equatable {
        /// Nothing that key names is lent or waited for
        case notBorrowed(String)
        /// A job borrowed it (xq run --sim, xq take --sim): it is returned when the job ends
        case byJob(Lease)
        /// Someone else borrowed it, or waits for it
        case someoneElse(String)
        /// The number is a job's or a turn's, not a loan's or a wait's: what it is, and which command takes it
        case notALoan(String)

        public var description: String {
            switch self {
            case .notBorrowed(let key): "\(key) is not borrowed or waited for"
            case .byJob(let l): "\(l.name) is borrowed by the job \(l.holder); it is returned when the job ends"
            case .someoneElse(let what): "\(what), not to you"
            case .notALoan(let what): what
            }
        }
    }

    /// What was given back: the simulators returned, or the wait withdrawn
    public enum Given: Sendable {
        case returned([Lease])
        case withdrew(SimWait)

        public var text: String {
            switch self {
            case .returned(let ls): "returned " + ls.map { "\($0.name) (\($0.holder))" }.joined(separator: ", ")
            case .withdrew(let w): "withdrew #\(w.id) \(w.label) (waiting for \(w.name))"
            }
        }
    }

    /// Give back a simulator: return a loan, or withdraw a wait. By number, or by simulator: then your own wait for
    /// it is withdrawn when you have no loan of it. Only what mine and mineWait say is yours, unless force: a job's
    /// loan needs force too. by: who did it, for the log
    public static func giveSim(_ key: String, force: Bool, mine: (Lease) -> Bool, mineWait: (SimWait) -> Bool,
                               by: String) throws -> Given {
        let st = Store.readState()
        let hits = leases(matching: key, in: st)
        let waits = waits(matching: key, in: st)
        // The number of a job or a turn (they share one counter): say what it is, and which command takes it
        if hits.isEmpty, waits.isEmpty, let n = Int(key.hasPrefix("#") ? String(key.dropFirst()) : key),
           let what = notALoan(n, in: st) {
            throw GiveRefusal.notALoan(what)
        }
        // A wait: by its number, or your own for the simulator named when you hold no loan of it
        let ownLoan = hits.contains { $0.jobId == nil && mine($0) }
        if let w = waits.first(where: { number(key, in: st) != nil || (!ownLoan && mineWait($0)) }) {
            if !force, !mineWait(w) { throw GiveRefusal.someoneElse("#\(w.id) is \(w.label), waiting for \(w.name)") }
            // An xq sim take that waits for it is told, so that it stops waiting (as xq cancel does for a waiting
            // xq run). Only if its pid is still that process. An MCP server is never signalled: its answer says
            // the wait is withdrawn
            if !w.agent, let started = ProcTable.startTime(of: w.waiter), started <= w.since.addingTimeInterval(1) {
                Darwin.kill(w.waiter, SIGTERM)
            }
            return .withdrew(try Lending.cancel(w.id, by: by) ?? w)
        }
        guard !hits.isEmpty else { throw GiveRefusal.notBorrowed(key) }
        if !force, let l = hits.first(where: { $0.jobId != nil }) { throw GiveRefusal.byJob(l) }
        if !force, let l = hits.first(where: { !mine($0) }) { throw GiveRefusal.someoneElse("\(l.name) is lent to \(l.holder)") }
        try Store.update { s in s.leases.removeAll { l in hits.contains { $0.udid == l.udid && $0.id == l.id && $0.jobId == l.jobId } } }
        for l in hits {
            Log.sims.notice("""
                returned \(l.name, privacy: .public) (\(l.udid, privacy: .public)), lent to \(l.holder, privacy: .public) \
                (\(by, privacy: .public))
                """)
        }
        return .returned(hits)
    }
}
