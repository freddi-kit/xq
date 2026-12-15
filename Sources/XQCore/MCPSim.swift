import Foundation
import MCP
import os

/// The MCP tools sim_take and sim_give: borrowing a simulator without a turn, with the same rules as take and give.
///
/// A wait keeps its place in the simulator's line between calls (Lending), and this server moves it along between
/// calls too (moveSimWaitsOnce). The lease belongs to the agent's process (Turn.agentOwner), so it ends with
/// sim_give, when that process exits, or after `minutes`. Several agents may share this server, so a wait or a lease
/// is known by its number, and by its label until the agent has the number
extension XQMCP {
    static let simTakeTool = Tool(name: "sim_take", description: """
        Borrow a simulator by name or UDID, without a turn in the build queue, and get its UDID: for screenshots, \
        recordings and interacting with an app already installed. To build or test on it, use take with \
        `simulators` instead. Boots it if it is shut down. Each simulator has its own line, apart from the build \
        queue: if someone else has it or came first, you wait up to `wait` seconds; if it is still not yours, the \
        answer says why and gives your number. Your place is kept, and the simulator is lent to you as soon as it \
        is free, so call sim_take again with `job` to keep waiting. It is yours until you call sim_give, until this \
        agent exits, or after `minutes`. Several agents may share this server, so keep the number: without `job`, \
        sim_take returns the simulator borrowed (or waited for) through this agent's process with the same label, \
        and otherwise gets in line; with the default label, a second sim_take without `job` is refused.
        """,
        inputSchema: schema([
            "simulator": ["type": "string", "description": "A simulator: a name (such as \"iPhone 17e\"), a UDID, or the first characters of a UDID. Not needed with job."],
            "job": ["type": "integer", "description": "The number sim_take gave you: keep waiting for it, or get it back."],
            "minutes": ["type": "integer", "description": "The most minutes to keep it. Default: leaseMinutes in the config (60)."],
            "label": ["type": "string", "description": "Who has it and why (shown to others). Default: \"an agent (MCP) in <folder>\"."],
            "wait": ["type": "integer", "description": "Seconds to wait for it in this call (0 to 600). Default 60."],
        ]),
        annotations: steering)

    static let simGiveTool = Tool(name: "sim_give", description: """
        Return a simulator borrowed with sim_take, or stop waiting for one, as soon as you are done with it. Give \
        the number sim_take returned (`job`), or the simulator. Only simulators this agent's process borrowed are \
        returned: one borrowed by a job is returned when the job ends, and someone else's only by its holder (or a \
        person, with xq sim give --force). A number whose loan has already ended (given back, its owner exited, or \
        its minutes ran out) is not an error: the answer says when and how it ended (`already`).
        """,
        inputSchema: schema([
            "job": ["type": "integer", "description": "The number sim_take returned."],
            "simulator": ["type": "string", "description": "A simulator: a name, a UDID, or the first characters of a UDID. Withdraws your wait for it, or returns your loan of it."],
        ]),
        annotations: steering)

    static func takeSim(_ a: Arguments) async throws -> Answer {
        let owner = Turn.agentOwner, me = getpid()
        let st = Store.readState()
        let myWaits = st.simWaits.filter { $0.agent && $0.waiter == me }
        let myLeases = st.leases.filter { $0.agent && $0.ownerPid == owner && $0.id != nil }
        let cwd = FileManager.default.currentDirectoryPath
        let label = a.string("label") ?? "an agent (MCP) in \((cwd as NSString).lastPathComponent)"
        let wait = min(max(a.int("wait") ?? 60, 0), 600)
        let sims = await Sims.list()
        let id: Int
        if let n = try a.optionalJob() {
            // Another agent's simulator is never handed out
            guard myWaits.contains(where: { $0.id == n }) || myLeases.contains(where: { $0.id == n }) else {
                let known = st.simWaits.contains { $0.id == n } || st.leases.contains { $0.id == n }
                let gone = st.returned(n).map { $0.text() } ?? "#\(n) is neither waiting nor lent any more (returned, timed out or given up)"
                throw ToolError(known ? "#\(n) is not a simulator borrowed through this agent's process (see sim_list)"
                                      : gone + "; call sim_take without job to borrow it again")
            }
            id = n
        } else {
            guard let key = a.string("simulator") else { throw ToolError("give the simulator, or the job number sim_take returned") }
            guard let sim = Sims.resolve(key, in: sims) else { throw ToolError("no such simulator: \(key) (see sim_list)") }
            let config = Store.config()
            if config.neverLends(sim.udid) { throw ToolError("\(Sims.PickError.neverLent(sim))") }
            // Part of a turn taken through this agent's process: waiting for it would wait for that turn
            if let l = st.leases.first(where: { $0.udid == sim.udid }), let j = l.jobId,
               let turn = st.running.first(where: { $0.id == j && $0.agentTake && $0.wrapperPid == owner }) {
                throw ToolError("""
                    \(sim.name) (\(sim.udid)) belongs to the turn #\(turn.id) \(turn.label), taken through this agent's \
                    process. If that turn is yours, use the simulator as it is; otherwise wait until it is given back
                    """)
            }
            // A turn this server queued with it: the turn gets it when it starts, and a loan now would make that turn
            // wait for this one
            if let turn = st.waiting.first(where: { $0.agentTake && $0.wrapperPid == me && $0.sims.contains(sim.udid) }) {
                throw ToolError("""
                    \(sim.name) (\(sim.udid)) is asked for by the turn #\(turn.id) \(turn.label), queued through this agent's \
                    process. If that turn is yours, it gets the simulator when it starts (take with job: \(turn.id)); \
                    otherwise wait until that turn is given back
                    """)
            }
            let same = myLeases.first { $0.udid == sim.udid && $0.label == label }.flatMap(\.id)
                ?? myWaits.first { $0.udid == sim.udid && $0.label == label }?.id
            if let same {
                // The same agent calling again before it kept the number. The default label tells no agent apart
                guard a.string("label") != nil else {
                    throw ToolError("""
                        #\(same) \(label) already \(myLeases.contains { $0.id == same } ? "has" : "waits for") \(sim.name) \
                        through this agent's process. If it is yours, call sim_take with job: \(same); otherwise give a \
                        label of your own to get in line too
                        """)
                }
                id = same
            } else {
                let minutes = a.int("minutes") ?? config.leaseMinutes
                guard minutes > 0 else { throw ToolError("minutes must be more than 0") }
                id = try Lending.enqueue(sim, label: label, minutes: minutes, owner: owner, waiter: me, agent: true).id
            }
        }
        let already = myLeases.contains { $0.id == id }
        let deadline = Date().addingTimeInterval(Double(wait))
        while true {
            let step = try await Lending.look(id).step
            switch step {
            case .lent(let l):
                let sim = await Sims.list().first { $0.udid == l.udid }
                if sim?.booted == false { await Sims.boot(l.udid, xcode: try? await Xcodes.resolve()) }
                let until = l.until.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
                let os = sim.map { " (\($0.os))" } ?? ""
                let text = (already ? "You already have" : "You have") + " \(l.name)\(os): \(l.udid)\n"
                    + "#\(id) \(l.label)\(until). When done, call sim_give with job: \(id)."
                var job: [String: Any] = ["id": id, "label": l.label, "phase": "lent"]
                if let u = l.until { job["until"] = iso(u) }
                var simulator: [String: Any] = ["name": l.name, "udid": l.udid]
                if let sim { simulator["os"] = sim.os }
                var json: [String: Any] = ["taken": true, "already": already, "job": job, "simulators": [simulator]]
                if let u = l.until { json["until"] = iso(u) }
                return Answer(text: text, json: json)
            case .gone:
                throw ToolError("#\(id) is neither waiting nor lent any more (returned, timed out or given up); call sim_take without job to borrow it again")
            case .waiting, .room:
                if Date() < deadline {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                let now = Store.readState()
                guard let w = now.simWaits.first(where: { $0.id == id }) else { continue }
                let p = Lending.place(of: w, in: now)
                // Waiting for room to boot it: the same blocker kinds as a job's (an agent may admit it)
                let (kind, why) = step.why ?? ("simulator", "")
                let admit = if case .room(.awaitingAgent) = step {
                    " If you were asked to manage it, admit it with admit (job: \(id))."
                } else { "" }
                let text = "#\(id) \(w.label) waits for \(w.name) (place \(p.place) of \(p.of)): \(why). Your place is kept "
                    + "and it is lent to you as soon as it is free; call sim_take with job: \(id) to keep waiting, or "
                    + "sim_give with job: \(id) to withdraw." + admit
                let job: [String: Any] = ["id": id, "label": w.label, "phase": "waiting"]
                return Answer(text: text, json: ["taken": false, "job": job, "position": p.place,
                                                 "simulators": [["name": w.name, "udid": w.udid]],
                                                 "blocker": ["kind": kind, "text": why]])
            }
        }
    }

    static func giveSim(_ a: Arguments) async throws -> Answer {
        let owner = Turn.agentOwner, me = getpid()
        let key: String
        if let n = try a.optionalJob() {
            key = "#\(n)"
        } else if let k = a.string("simulator") {
            key = k
        } else {
            throw ToolError("give the job number sim_take returned, or the simulator")
        }
        // Loans that have already ended are cleaned up first, so that giving one back says how it ended
        let table = await ProcTable.current()
        _ = try? Store.update { Scheduler.tidy(&$0, procs: table) }
        let given: Control.Given
        do {
            given = try Control.giveSim(key, force: false, mine: { $0.agent && $0.ownerPid == owner },
                                        mineWait: { $0.agent && $0.waiter == me }, by: "MCP")
        } catch let r as Control.GiveRefusal {
            switch r {
            case .notBorrowed: throw ToolError("\(r) (see sim_list)")
            case .byJob: throw ToolError("\(r): give its turn back with give, or wait for the job")
            case .someoneElse: throw ToolError("\(r): only the one who borrowed it gives it back")
            }
        }
        switch given {
        case .returned(let ls):
            return Answer(text: given.text, json: ["returned": ls.map { l -> [String: Any] in
                var o: [String: Any] = ["name": l.name, "udid": l.udid]
                if let id = l.id { o["id"] = id }
                return o
            }])
        case .withdrew(let w):
            return Answer(text: given.text, json: ["withdrew": [["id": w.id, "name": w.name, "udid": w.udid]]])
        case .already(let r):
            var o: [String: Any] = ["id": r.id, "name": r.name, "label": r.label, "how": r.how, "at": iso(r.at), "lent": r.wasLent]
            if let reason = r.reason { o["reason"] = reason }
            return Answer(text: given.text, json: ["already": o])
        }
    }

    /// One look at the simulators this server waits for: each one that is free for it now (with room to boot it) is
    /// lent, and booted
    static func moveSimWaitsOnce() async {
        let me = getpid()
        let mine = Store.readState().simWaits.filter { $0.waiter == me }
        for w in mine {
            guard case .lent(let l)? = try? await Lending.look(w.id).step else { continue }
            if l.boot { await Sims.boot(l.udid, xcode: try? await Xcodes.resolve()) }
        }
    }
}
