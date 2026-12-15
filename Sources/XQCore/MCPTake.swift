import Foundation
import MCP
import os

/// The MCP tools take and give: an agent takes a turn before work that xq run cannot wrap (Xcode's MCP tools, or
/// several commands in a row), and gives it back when done.
///
/// The take waits in the same queue as xq run. This server is its waiter, and keeps it moving between tool calls
/// too (moveTakes), so the queue never stalls on an agent that has not called again yet. Once it starts, the turn
/// belongs to the agent's process (Turn.agentOwner): it ends with give, when that process exits, or after `minutes`.
///
/// One server may serve several agents at once (subagents of one session share it and its parent process), so
/// neither the processes nor the server tell whose turn it is. Each turn is known by its job number, and by its
/// label until the agent has the number
extension XQMCP {
    static let takeTool = Tool(name: "take", description: """
        Take a turn in the queue before work that `xq run` cannot wrap: building, testing or running an app through \
        Xcode (for example Xcode's MCP tools BuildProject, RunAllTests, RunSomeTests, RunProject and device \
        interaction), or several builds and tests in a row. Waits in the same first-come, first-served queue as \
        `xq run`, then holds one slot, and the simulators you name (booted), until you call give, until this agent \
        exits, or after `minutes`. Several agents (subagents, for example) may share this server, so a turn is known \
        by its job number: keep the number from the answer. If the turn has not come within `wait` seconds, the \
        answer says why it waits; your place is kept and the turn starts as soon as it may, so call take again with \
        `job` to keep waiting. Commands you run from a shell are inside the turn only with XQ_JOB_ID set to its \
        number (`XQ_JOB_ID=12 xq run -- xcodebuild ...`); a plain `xq run` waits in the queue like any other job. \
        Without `job`, take returns the turn of this agent's process with the same label, if there is one, and \
        otherwise queues a new one, so give a label of your own: with the default label, a second take without \
        `job` is refused while the first turn is queued or held.
        """,
        inputSchema: schema([
            "label": ["type": "string", "description": "What the turn is for (shown to others). Default: \"an agent (MCP) in <folder>\"."],
            "job": ["type": "integer", "description": "The job number of a turn you took with take: keep waiting for it, or get it back."],
            "simulators": ["type": "array", "items": ["type": "string"],
                           "description": "Simulators to borrow with the turn: a name (such as \"iPhone 17e\"), a UDID, or the first characters of a UDID. [\"all\"] borrows every simulator (none is booted)."],
            "minutes": ["type": "integer", "description": "The most minutes to keep the turn. Default: leaseMinutes in the config (60)."],
            "wait": ["type": "integer", "description": "Seconds to wait for the turn in this call (0 to 600). Default 60."],
        ]), annotations: steering)

    static let giveTool = Tool(name: "give", description: """
        Give back the turn taken with take, and its simulators, as soon as the work is done (also when it failed), \
        so the next job can start. Give the job number that take returned: several agents may share this server, \
        so give never guesses which turn is yours. Only turns taken through this agent's process can be given back.
        """,
        inputSchema: schema(["job": ["type": "integer", "description": "The job number of the turn (from take). A simulator's number (sim_take) is refused with what it is: use sim_give."]],
                            required: ["job"]),
        annotations: steering)

    /// Takes this server waits for, with what they need to start
    actor PendingTakes {
        static let shared = PendingTakes()

        struct Item: Sendable {
            var sims: [Sim]
            var hold: Turn.Hold
        }

        private var items: [Int: Item] = [:]

        func add(_ id: Int, _ item: Item) { items[id] = item }
        func remove(_ id: Int) { items[id] = nil }
        func all() -> [Int: Item] { items }
        func item(_ id: Int) -> Item? { items[id] }
    }

    /// Keeps this server's waiting takes, and its waits for simulators, moving until the task is cancelled (runs alongside the stdio server)
    static func moveTakes() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            _ = await moveTakesOnce()
            await moveSimWaitsOnce()
        }
    }

    /// One look at this server's waiting takes: the one at the head of the queue starts if it may, and its
    /// simulators are booted. Returns what each one that was looked at waits for (or that it started)
    static func moveTakesOnce() async -> [Int: Turn.Result] {
        let pending = await PendingTakes.shared.all()
        guard !pending.isEmpty else { return [:] }
        let st = Store.readState()
        var out: [Int: Turn.Result] = [:]
        for (id, p) in pending {
            guard let j = st.jobs.first(where: { $0.id == id }), j.phase == .waiting else {
                await PendingTakes.shared.remove(id)
                continue
            }
            // Only the head of the queue may start; the others wait for it
            if let first = st.waiting.first, first.id != id {
                out[id] = .waiting(.ahead(first))
                continue
            }
            guard let r = try? await Turn.step(id, sims: p.sims, take: p.hold) else { continue }
            out[id] = r.result
            if case .started(let job) = r.result {
                await PendingTakes.shared.remove(id)
                _ = await Turn.bootSims(of: job)
            }
        }
        return out
    }

    static func take(_ a: Arguments) async throws -> Answer {
        let owner = Turn.agentOwner, me = getpid()
        let mine = Turn.takes(owner: owner, waiter: me, in: Store.readState()).filter(\.agentTake)
        let cwd = FileManager.default.currentDirectoryPath
        let label = a.string("label") ?? "an agent (MCP) in \((cwd as NSString).lastPathComponent)"
        let wait = min(max(a.int("wait") ?? 60, 0), 600)
        var job: Job
        if let id = try a.optionalJob() {
            // Another agent's turn, or a job that is not a turn, is never handed out
            guard let found = mine.first(where: { $0.id == id }) else {
                let st = Store.readState()
                // A simulator's wait or loan (they share one counter): say so, and which tool takes it
                if st.simWaits.contains(where: { $0.id == id }) || st.leases.contains(where: { $0.id == id }) {
                    throw ToolError(Control.missing(id, in: st))
                }
                let exists = st.jobs.contains { $0.id == id }
                throw ToolError(exists ? "#\(id) is not a turn taken through this agent's process (see status); call take without job to queue one"
                                       : "#\(id) is no longer in the queue (given back, timed out or cancelled); call take without job to queue a new turn")
            }
            job = found
        } else if let same = mine.first(where: { $0.label == label && $0.phase == .running })
                    ?? mine.first(where: { $0.label == label }) {
            // The same agent calling again before it kept the number. A turn with another label is someone else's.
            // The default label tells no agent apart (subagents share the folder too): neither hand that turn out nor
            // queue a second one behind it, which would wait for this agent's own turn
            guard a.string("label") != nil else {
                throw ToolError("""
                    #\(same.id) \(same.label) is already \(same.phase == .running ? "held" : "queued") through this \
                    agent's process. If it is yours, call take with job: \(same.id); otherwise give a label of your own \
                    to queue another turn
                    """)
            }
            job = same
        } else {
            let config = Store.config()
            let minutes = a.int("minutes") ?? config.leaseMinutes
            guard minutes > 0 else { throw ToolError("minutes must be more than 0") }
            var keys: [String] = []
            if case .array(let list)? = a.values["simulators"] {
                keys = list.compactMap { if case .string(let s) = $0 { s } else { nil } }
            } else if let one = a.string("simulators") {
                keys = [one]
            }
            var picked: (sims: [Sim], all: Bool) = ([], false)
            if !keys.isEmpty {
                do { picked = try Sims.pick(keys, in: await Sims.list(), config: config) } catch {
                    if case .noSuch = error { throw ToolError("\(error) (see sim_list)") }
                    throw ToolError("\(error)")
                }
            }
            // A simulator borrowed, or waited for, with sim_take through this agent's process: the turn would wait
            // for that loan or that wait. Several agents may share the process, so it is not taken to be this one's
            let st = Store.readState()
            for s in picked.sims where !picked.all {
                if let l = st.leases.first(where: { $0.udid == s.udid && $0.agent && $0.ownerPid == owner }) {
                    throw ToolError("""
                        \(s.name) is lent to \(l.holder) through this agent's process (sim_take), so a turn with it would \
                        wait for that loan. If it is yours, give it back with sim_give\(l.id.map { " job: \($0)" } ?? "") and \
                        take the turn with it; otherwise leave it out, or wait until it is given back
                        """)
                }
                if let w = st.simWaits.first(where: { $0.udid == s.udid && $0.agent && $0.waiter == me }) {
                    throw ToolError("""
                        \(s.name) is waited for by #\(w.id) \(w.label) through this agent's process (sim_take), so a turn \
                        with it would wait behind it. If it is yours, withdraw it with sim_give job: \(w.id) and take the \
                        turn with it; otherwise leave it out
                        """)
                }
            }
            // A simulator lent to a shell above this server (xq sim take --owner) is used as it is
            let (sims, loans, notes) = Turn.withoutLoansAbove(picked.sims, pid: me, state: st,
                                                               procs: st.leases.isEmpty ? ProcTable([]) : await ProcTable.current())
            job = try Turn.enqueue(label: label, cwd: cwd, sims: sims.map(\.udid), waiter: me, agent: true,
                                   allSims: picked.all, loans: loans, notes: notes)
            await PendingTakes.shared.add(job.id, .init(sims: sims, hold: .init(owner: owner, minutes: minutes)))
        }
        if job.phase == .running { return taken(job, sims: await Turn.bootSims(of: job), already: true) }
        if await PendingTakes.shared.item(job.id) == nil {
            // Queued by this server but no longer moved along (cannot happen while the server runs): move it again
            let all = await Sims.list()
            let minutes = a.int("minutes") ?? Store.config().leaseMinutes
            await PendingTakes.shared.add(job.id, .init(sims: job.sims.compactMap { u in all.first { $0.udid == u } },
                                                        hold: .init(owner: owner, minutes: max(1, minutes))))
        }
        let deadline = Date().addingTimeInterval(Double(wait))
        var why: Scheduler.Blocker?
        while true {
            let r = await moveTakesOnce()
            guard let now = Store.readState().jobs.first(where: { $0.id == job.id }) else {
                await PendingTakes.shared.remove(job.id)
                throw ToolError("#\(job.id) left the queue while waiting (someone cancelled it?)")
            }
            job = now
            if job.phase == .running { return taken(job, sims: await Turn.bootSims(of: job), already: false) }
            if case .waiting(let b)? = r[job.id] { why = b }
            if Date() >= deadline { break }
            try? await Task.sleep(for: .seconds(2))
        }
        let st = Store.readState()
        let position = st.waiting.firstIndex { $0.id == job.id }.map { $0 + 1 }
        let mineRunning = Turn.takes(owner: owner, waiter: me, in: st).filter { $0.agentTake && $0.phase == .running }
        let held = mineRunning.isEmpty ? nil : mineRunning.map { "#\($0.id) \($0.label)" }.joined(separator: ", ")
        var json: [String: Any] = ["taken": false, "job": jobJSON(job), "position": position as Any? ?? NSNull()]
        if let why { json["blocker"] = blockerJSON(why, job: job) }
        let waitText: String = "#\(job.id) \(job.label) waits" + (position.map { " (place \($0) of \(st.waiting.count))" } ?? "")
            + (why.map { ": \($0.text)" } ?? "")
            + ". Your place is kept and the turn starts as soon as it may; call take with job: \(job.id) to keep waiting, "
            + "or give with job: \(job.id) to withdraw."
        let note = held.map { " Turns held through this agent's process: \($0). This one may wait for them: if they are yours and done, give them back." }
        let text = waitText + (note ?? "")
        return Answer(text: text, json: json)
    }

    static func taken(_ job: Job, sims: [Sim], already: Bool) -> Answer {
        let until = job.until.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
        var lines = [(already ? "You already hold the turn" : "You hold the turn") + ": #\(job.id) \(job.label)\(until)."]
        for s in sims { lines.append("Simulator \(s.name) (\(s.os)): \(s.udid)") }
        for n in job.notes { lines.append(n.line) }
        lines.append("""
            Build, test and run now. Commands you run from a shell are inside the turn only with XQ_JOB_ID=\(job.id) \
            (for example `XQ_JOB_ID=\(job.id) xq run -- xcodebuild ...`); a plain `xq run` waits in the queue. \
            When done, call give with job: \(job.id).
            """)
        var json: [String: Any] = ["taken": true, "already": already, "job": jobJSON(job),
                                   "simulators": sims.map { ["name": $0.name, "udid": $0.udid, "os": $0.os] }]
        if let u = job.until { json["until"] = iso(u) }
        return Answer(text: lines.joined(separator: "\n"), json: json)
    }

    static func give(_ a: Arguments) async throws -> Answer {
        // Without a number, "this agent's turns" would be every turn of the agents sharing this server
        guard let id = try a.optionalJob() else {
            throw ToolError("give the job number of your turn (job: <number>, as take returned it; see status)")
        }
        let mine = Turn.takes(owner: Turn.agentOwner, waiter: getpid(), in: Store.readState()).filter(\.agentTake).map(\.id)
        // Someone else's turn is theirs to give back (cancel takes it back, with care)
        guard mine.contains(id) else {
            let st = Store.readState()
            // A simulator's wait or loan, a job that has ended or no number at all: say what it is
            guard let j = st.jobs.first(where: { $0.id == id }) else { throw ToolError(Control.missing(id, in: st)) }
            if !j.isTake {
                throw ToolError("#\(id) \(j.label) is a job that runs a command, not a turn: it ends with its command (to stop it: cancel with job: \(id))")
            }
            throw ToolError("#\(id) is not a turn taken through this agent's process (see status)")
        }
        let job = try Turn.give(id, by: by)
        await PendingTakes.shared.remove(id)
        return Answer(text: "gave back #\(job.id) \(job.label)" + (job.sims.isEmpty ? "" : " and its simulators"),
                      json: ["given": [jobJSON(job)]])
    }
}
