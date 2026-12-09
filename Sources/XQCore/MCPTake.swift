import Foundation
import MCP
import os

/// The MCP tools take and give: an agent takes a turn before work that xq run cannot wrap (Xcode's MCP tools, or
/// several commands in a row), and gives it back when done.
///
/// The take waits in the same queue as xq run. This server is its waiter, and keeps it moving between tool calls
/// too (moveTakes), so the queue never stalls on an agent that has not called again yet. Once it starts, the turn
/// belongs to the agent (Turn.agentOwner): it ends with give, when the agent exits, or after `minutes`
extension XQMCP {
    static let takeTool = Tool(name: "take", description: """
        Take a turn in the queue before work that `xq run` cannot wrap: building, testing or running an app through \
        Xcode (for example Xcode's MCP tools BuildProject, RunAllTests, RunSomeTests, RunProject and device \
        interaction), or several builds and tests in a row. Waits in the same first-come, first-served queue as \
        `xq run`, then holds one slot, and the simulators you name (booted), until you call give, until this agent \
        exits, or after `minutes`. While you hold it, `xq run` from this session starts at once. If the turn has not \
        come within `wait` seconds, the answer says why it waits; your place is kept and the turn starts as soon as \
        it may, so call take again to keep waiting. Calling take while you hold a turn returns that turn.
        """,
        inputSchema: schema([
            "label": ["type": "string", "description": "What the turn is for (shown to others). Default: \"an agent (MCP) in <folder>\"."],
            "simulators": ["type": "array", "items": ["type": "string"],
                           "description": "Simulators to borrow with the turn, by name (such as \"iPhone 17e\") or UDID."],
            "minutes": ["type": "integer", "description": "The most minutes to keep the turn. Default: leaseMinutes in the config (60)."],
            "wait": ["type": "integer", "description": "Seconds to wait for the turn in this call (0 to 600). Default 60."],
        ]), annotations: steering)

    static let giveTool = Tool(name: "give", description: """
        Give back the turn taken with take, and its simulators, as soon as the work is done (also when it failed), \
        so the next job can start. Without `job`, gives back every turn this agent holds or waits for. Only this \
        agent's turns can be given back.
        """,
        inputSchema: schema(["job": ["type": "integer", "description": "The job number of the turn. Default: all of this agent's."]]),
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

    /// Keeps this server's waiting takes moving until the task is cancelled (runs alongside the stdio server)
    static func moveTakes() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            _ = await moveTakesOnce()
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
        let mine = Turn.takes(owner: owner, waiter: me, in: Store.readState())
        if let held = mine.first(where: { $0.phase == .running }) {
            return taken(held, sims: await Turn.bootSims(of: held), already: true)
        }
        let wait = min(max(a.int("wait") ?? 60, 0), 600)
        var job: Job
        if let waiting = mine.first(where: { $0.phase == .waiting }), await PendingTakes.shared.item(waiting.id) != nil {
            job = waiting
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
            var sims: [Sim] = []
            var udids: [String] = []
            if !keys.isEmpty {
                let all = await Sims.list()
                for k in keys {
                    guard let s = Sims.resolve(k, in: all) else { throw ToolError("no such simulator: \(k) (see sim_list)") }
                    if config.neverUse.contains(s.udid) { throw ToolError("\(s.name) is never lent (neverUse in the config)") }
                    if !udids.contains(s.udid) {
                        udids.append(s.udid)
                        sims.append(s)
                    }
                }
            }
            let cwd = FileManager.default.currentDirectoryPath
            let label = a.string("label") ?? "an agent (MCP) in \((cwd as NSString).lastPathComponent)"
            job = try Turn.enqueue(label: label, cwd: cwd, sims: udids, waiter: me)
            await PendingTakes.shared.add(job.id, .init(sims: sims, hold: .init(owner: owner, minutes: minutes)))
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
        var json: [String: Any] = ["taken": false, "job": jobJSON(job), "position": position as Any? ?? NSNull()]
        if let why { json["blocker"] = blockerJSON(why, job: job) }
        let text = "#\(job.id) \(job.label) waits" + (position.map { " (place \($0) of \(st.waiting.count))" } ?? "")
            + (why.map { ": \($0.text)" } ?? "")
            + ". Your place is kept and the turn starts as soon as it may; call take again to keep waiting, or give to withdraw."
        return Answer(text: text, json: json)
    }

    static func taken(_ job: Job, sims: [Sim], already: Bool) -> Answer {
        let until = job.until.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
        var lines = [(already ? "You already hold the turn" : "You hold the turn") + ": #\(job.id) \(job.label)\(until)."]
        for s in sims { lines.append("Simulator \(s.name) (\(s.os)): \(s.udid)") }
        lines.append("Build, test and run now; `xq run` from this session starts at once. Call give when done.")
        var json: [String: Any] = ["taken": true, "already": already, "job": jobJSON(job),
                                   "simulators": sims.map { ["name": $0.name, "udid": $0.udid, "os": $0.os] }]
        if let u = job.until { json["until"] = iso(u) }
        return Answer(text: lines.joined(separator: "\n"), json: json)
    }

    static func give(_ a: Arguments) async throws -> Answer {
        let mine = Turn.takes(owner: Turn.agentOwner, waiter: getpid(), in: Store.readState()).map(\.id)
        let ids: [Int]
        if let id = try a.optionalJob() {
            // Someone else's turn is theirs to give back (cancel takes it back, with care)
            guard mine.contains(id) else { throw ToolError("#\(id) is not a turn this agent took (see status)") }
            ids = [id]
        } else {
            guard !mine.isEmpty else { throw ToolError("this agent holds no turn (see status)") }
            ids = mine
        }
        var given: [Job] = []
        for id in ids {
            given.append(try Turn.give(id, by: by))
            await PendingTakes.shared.remove(id)
        }
        let text = given.map { "gave back #\($0.id) \($0.label)" + ($0.sims.isEmpty ? "" : " and its simulators") }.joined(separator: "\n")
        return Answer(text: text, json: ["given": given.map { jobJSON($0) }])
    }
}
