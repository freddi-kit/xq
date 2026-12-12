import Foundation
import MCP
import os

/// The MCP server of `xq mcp`. A coding agent (for example Claude Code, with `claude mcp add xq -- xq mcp`) connects
/// over stdio and can see and steer the queue: status, explain, history, admit, hold, release, front, cancel,
/// simulators, policies and config files.
///
/// The tools are plain functions here (XQMCP.call), so the tests can call them without stdio. Each one is quick and
/// takes the state lock only for a moment (Store.update); slow work (ps, simctl, booting) happens outside the lock.
public enum XQMCP {
    /// Shown to the agent when it connects
    public static let instructions = """
        xq is a build queue and simulator lender shared by every project, terminal and agent on this Mac. \
        Heavy commands (xcodebuild and the like) run through `xq run`, wait in one first-come, first-served queue, \
        and start when the policy says the Mac has room. Before building, testing or running an app through Xcode \
        (such as Xcode's MCP tools), take a turn with take, and give it back with give when done. Several agents may \
        share this server, so keep the job number take returns: pass it to give, and run shell commands inside the \
        turn with XQ_JOB_ID=<number> xq run. Read the guide \
        tool once before your first build or test, then start with the status tool. Use explain to see why a job \
        waits. admit, hold, release, front and cancel change the queue for everyone on this Mac, and policy_use and \
        config_use change the settings for everyone: use them with care, and only for jobs you were asked to manage. \
        Under the agent policy, every job beyond `slots` waits until you (or a person) admit it.
        """

    /// Who made a change, as shown in xq status and the log
    static let by = "MCP"

    // MARK: Server

    /// A server with every tool registered (not started)
    public static func server(version: String) async -> Server {
        let server = Server(name: "xq", version: version, title: "xq build queue", instructions: instructions,
                            capabilities: .init(tools: .init(listChanged: false)))
        await server.withMethodHandler(ListTools.self) { _ in .init(tools: tools) }
        await server.withMethodHandler(CallTool.self) { params in await call(params.name, params.arguments) }
        return server
    }

    /// Serve over stdin and stdout until the client closes stdin. Nothing else may write to stdout meanwhile
    public static func serveStdio(version: String) async throws {
        let server = await server(version: version)
        // Remember the executable as it is now, to notice when xq is reinstalled while this server runs
        let installed = InstalledCheck.running
        Log.mcp.notice("serving \(installed.path, privacy: .public) over stdio (pid \(getpid(), privacy: .public), version \(version, privacy: .public))")
        try await server.start(transport: StdioTransport()) { client, _ in
            Log.mcp.notice("client connected: \(client.name, privacy: .public) \(client.version, privacy: .public)")
        }
        // Takes this server waits for keep moving between tool calls
        let mover = Task { await moveTakes() }
        await server.waitUntilCompleted()
        mover.cancel()
        await server.stop()
        Log.mcp.notice("the client closed the connection")
    }

    // MARK: Tools

    static let job: Value = ["type": "integer", "description": "The job number, as in status (#12 is 12)."]

    static func schema(_ properties: [String: Value] = [:], required: [String] = []) -> Value {
        .object(["type": "object", "properties": .object(properties), "required": .array(required.map { .string($0) }),
                 "additionalProperties": false])
    }

    static let readOnly = Tool.Annotations(readOnlyHint: true, openWorldHint: false)
    static let steering = Tool.Annotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
    static let destructive = Tool.Annotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)

    public static let tools: [Tool] = [
        Tool(name: "status", description: """
            What xq is doing now, the same as `xq status`: the machine (CPU, memory, pressure, heat), the slots and \
            whether one more job fits, running jobs, waiting jobs in queue order with why the first one waits, any \
            admit or hold, the waits to borrow a simulator and why each waits (`simulatorWaits`), programs such as \
            xcodebuild running outside xq, simulators and who has them, and recent jobs. `counts` has how many run \
            and wait: `waiting` is jobs plus simulator waits. A job that uses a simulator loan (`xq sim take`, \
            sim_take) lists it in its `loans`, and the loan names the job in `usedBy`: the two are one piece of \
            work, counted once, so `counts.running` is the number of builds and tests under way. Read this first.
            """,
             inputSchema: schema([
                "simulators": ["type": "boolean", "description": "List simulators too (a little slower). Default true."],
                "history": ["type": "integer", "description": "How many recent jobs to include. Default 5."],
             ]), annotations: readOnly),
        takeTool,
        giveTool,
        Tool(name: "guide", description: """
            How to work through xq, in Markdown: xq run for commands, take and give around work in Xcode (and \
            Xcode's MCP tools), simulators, and the rules for a queue shared with others. Read it once before your \
            first build or test. The same as `xq guide`.
            """, inputSchema: schema(), annotations: readOnly),
        Tool(name: "explain", description: """
            Why a waiting job waits: the rule that stops it now, what it would wait for at the head of the queue, what \
            the policy in use and the built-in rule say, and the full `ctx` a policy script gets (machine, usage, \
            estimate, running jobs, programs outside xq, slots, config). Without `job`, explains the head of the queue.
            """,
             inputSchema: schema(["job": job]), annotations: readOnly),
        Tool(name: "history", description: "Finished jobs, newest last: result, how long they took, CPU and memory, and the policy that let them in.",
             inputSchema: schema(["count": ["type": "integer", "description": "How many. Default 20."]]), annotations: readOnly),
        Tool(name: "admit", description: """
            Let a waiting job start without the room check: the policy, maxSlots, the ramp-up pause and the CPU and \
            memory checks are skipped for this job. Queue order still applies (use front as well to move it ahead), \
            and xq still never overlaps jobs that write the same DerivedData, never lends a simulator twice, and \
            keeps --solo jobs alone. Refused while one of the job's simulators is lent to someone else (admit it \
            once the simulator is free). Replaces a hold. Under the agent policy, every job beyond `slots` needs this \
            to start. Undo with release. `job` may also be the number of a wait to borrow a simulator (sim_take, xq \
            sim take): it may then boot the simulator without the room check, which under the agent policy it needs \
            to boot one beyond `slots`.
            """,
             inputSchema: schema(["job": job, "reason": ["type": "string", "description": "Why (shown in xq status)."]],
                                 required: ["job"]), annotations: steering),
        Tool(name: "hold", description: """
            Keep a waiting job waiting, with a reason that its owner sees in xq status, the menu bar and their \
            waiting `xq run`, until admit or release. The job keeps its place, so the jobs behind it wait too; use \
            front to let another go first.
            """,
             inputSchema: schema(["job": job, "reason": ["type": "string", "description": "Why it waits. Required."]],
                                 required: ["job", "reason"]), annotations: steering),
        Tool(name: "release", description: "Clear the admit or hold of a waiting job, so the policy decides again.",
             inputSchema: schema(["job": job], required: ["job"]), annotations: steering),
        Tool(name: "front", description: "Move a waiting job to the front of the queue. Running jobs are not stopped.",
             inputSchema: schema(["job": job], required: ["job"]), annotations: steering),
        Tool(name: "cancel", description: """
            Stop someone's job: a running job gets SIGTERM (its command and everything under it stop, the same as \
            `xq cancel`), and a waiting job is withdrawn. The job may belong to another person, terminal or agent, \
            and its work is lost. Use it with care, only when you were asked to or the job is clearly yours.
            """,
             inputSchema: schema(["job": job], required: ["job"]), annotations: destructive),
        Tool(name: "sim_list", description: "All simulators: booted or not, who has borrowed each one, and which are used outside xq.",
             inputSchema: schema(), annotations: readOnly),
        simTakeTool,
        simGiveTool,
        Tool(name: "sim_limit", description: """
            How many simulators may be booted at once (maxBootedSimulators): beyond it, booting one for sim_take or \
            xq sim take waits until one shuts down. Every booted simulator counts, also those of jobs and those \
            booted outside xq. Without `max`, it only answers the limit and how many are booted. Under the agent \
            policy, an agent may change it for everyone on this Mac (0 for no limit), for example when the Mac is \
            short of memory; the person sees the limit in the menu bar and xq status, and the change is logged. \
            Under another policy, only the person changes it (the menu bar, or the config).
            """,
             inputSchema: schema(["max": ["type": "integer", "description": "The most simulators booted at once; 0 for no limit."]]),
             annotations: steering),
        Tool(name: "policy_list", description: """
            The policies that can be chosen and the one in use. A policy decides whether one more job may start \
            beyond `slots`: built-in ones (cores, sims, agent) and JavaScript scripts.
            """,
             inputSchema: schema(), annotations: readOnly),
        Tool(name: "policy_use", description: """
            Choose the policy for everyone on this Mac (written to the user's config file in use, like \
            `xq policy use`). A project whose .xq/config.json sets a policy keeps its own. Use it with care.
            """,
             inputSchema: schema(["name": ["type": "string", "description": "A name from policy_list."]], required: ["name"]),
             annotations: destructive),
        Tool(name: "config_list", description: "The user's config files and the one in use.",
             inputSchema: schema(), annotations: readOnly),
        Tool(name: "config_use", description: "Switch the config file in use for everyone on this Mac, like `xq config use`. Use it with care.",
             inputSchema: schema(["name": ["type": "string", "description": "A name from config_list."]], required: ["name"]),
             annotations: destructive),
    ]

    /// Runs a tool. Failures come back as a result with isError, never as a thrown error
    public static func call(_ name: String, _ arguments: [String: Value]?) async -> CallTool.Result {
        let args = Arguments(arguments ?? [:])
        let start = Date()
        let result: CallTool.Result
        // A server that started before xq was reinstalled says so in every answer
        let stale = await InstalledCheck.running.note()
        let notes: [Tool.Content] = stale.map { [.text(text: $0, annotations: nil, _meta: nil)] } ?? []
        do {
            let answer = try await run(name, args)
            result = try .init(content: notes + [.text(text: answer.text, annotations: nil, _meta: nil)],
                               structuredContent: value(answer.json))
        } catch {
            let why = (error as? ToolError)?.message ?? "\(error)"
            result = .init(content: notes + [.text(text: why, annotations: nil, _meta: nil)], isError: true)
        }
        if let stale { Log.mcp.notice("\(stale, privacy: .public)") }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let failed = result.isError == true
        Log.mcp.info("""
            \(name, privacy: .public)(\(args.summary, privacy: .public)): \(failed ? "failed" : "done", privacy: .public) \
            in \(ms, privacy: .public) ms
            """)
        return result
    }

    struct ToolError: Error, CustomStringConvertible {
        var message: String
        var description: String { message }
        init(_ message: String) { self.message = message }
    }

    /// A tool's answer: readable text, and the same as JSON (structured content)
    struct Answer {
        var text: String
        var json: [String: Any]
    }

    static func run(_ name: String, _ a: Arguments) async throws -> Answer {
        switch name {
        case "status":
            let snap = await Snapshot.take(sims: a.bool("simulators") ?? true)
            return status(snap, history: max(0, a.int("history") ?? 5), installed: await InstalledCheck.running.replacedBy())
        case "explain":
            let id = try a.optionalJob()
            async let measuring = Resources.measured()
            let procs = await ProcTable.current()
            let machine = await measuring
            let state = (try? Store.update { s -> State in
                Scheduler.tidy(&s, procs: procs)
                return s
            }) ?? Store.readState()
            return try await explain(job: id, state: state, procs: procs, config: Store.config(), resources: machine)
        case "history":
            return history(Store.readState(), count: max(1, a.int("count") ?? 20))
        case "admit":
            let id = try a.job()
            if Store.readState().simWaits.contains(where: { $0.id == id }) {
                let w = try Control.admitSim(id, reason: a.string("reason"), by: by)
                let p = Lending.place(of: w, in: Store.readState())
                return Answer(text: "admitted #\(w.id) \(w.label): it boots \(w.name) without the room check when its turn "
                                  + "comes (place \(p.place) of \(p.of) for it).",
                              json: ["simWait": ["id": w.id, "label": w.label, "name": w.name, "udid": w.udid],
                                     "position": p.place])
            }
            let job = try Control.admit(id, reason: a.string("reason"), by: by)
            return steered(job, "admitted #\(job.id) \(job.label). It starts when its turn in the queue comes, without the room check "
                           + "(it still waits for the same DerivedData and --solo).")
        case "hold":
            guard let reason = a.string("reason") else { throw ToolError("give a reason for the hold") }
            let job = try Control.hold(try a.job(), reason: reason, by: by)
            return steered(job, "held #\(job.id) \(job.label): \(reason). It keeps its place; the jobs behind it wait too.")
        case "release":
            let job = try Control.release(try a.job(), by: by)
            return steered(job, "released #\(job.id) \(job.label): the policy decides again.")
        case "front":
            let job = try Control.front(try a.job(), by: by)
            return steered(job, "moved #\(job.id) \(job.label) to the front of the queue.")
        case "cancel":
            let job = try Control.cancel(try a.job(), by: by)
            // A take runs no command: it is taken back, and nothing is signalled
            if job.isTake {
                return Answer(text: "took back #\(job.id) \(job.label) (a turn: nothing was signalled).", json: ["job": jobJSON(job)])
            }
            let what = job.phase == .running ? "asked #\(job.id) \(job.label) to stop (SIGTERM to its xq run)"
                : "withdrew #\(job.id) \(job.label) from the queue (SIGTERM to its waiting xq run)"
            return Answer(text: what + ".", json: ["job": jobJSON(job), "signal": "SIGTERM"])
        case "sim_list":
            let snap = await Snapshot.take(sims: true, light: true, policy: false)
            let limit = snap.config.maxBootedSimulators.map { "at most \($0) simulators booted (\(snap.sims.filter(\.booted).count) now)\n" } ?? ""
            return Answer(text: snap.sims.isEmpty ? "no simulators found" : limit + snap.sims.map { Format.simLine($0, in: snap) }.joined(separator: "\n"),
                          json: ["simulators": snap.sims.map { simJSON($0, in: snap) },
                                 "maxBooted": snap.config.maxBootedSimulators as Any? ?? NSNull(),
                                 "booted": snap.sims.filter(\.booted).count])
        case "sim_limit":
            if let n = a.int("max") {
                guard n >= 0 else { throw ToolError("max must be 0 (no limit) or more") }
                guard Policy.byAgent(Store.config()) else {
                    throw ToolError("""
                        only under the agent policy may an agent change it (the policy is \(Policy.name(Store.config()))); \
                        ask the person to change it in the menu bar or in the config (maxBootedSimulators)
                        """)
                }
                try Control.setMaxBootedSimulators(n, by: "MCP")
            }
            let limit = Store.config().maxBootedSimulators
            let booted = await Sims.list().filter(\.booted).count
            let text = (limit.map { "at most \($0) simulators booted" } ?? "no limit on booted simulators")
                + " (\(booted) booted now, config \(Store.activeConfig.name))"
            return Answer(text: text, json: ["max": limit as Any? ?? NSNull(), "booted": booted, "config": Store.activeConfig.name])
        case "guide":
            return Answer(text: AgentGuide.text, json: ["guide": AgentGuide.text, "version": XQVersion.current])
        case "take":
            return try await take(a)
        case "give":
            return try await give(a)
        case "sim_take":
            return try await takeSim(a)
        case "sim_give":
            return try await giveSim(a)
        case "policy_list":
            return policies()
        case "policy_use":
            guard let name = a.string("name") else { throw ToolError("give a policy name (see policy_list)") }
            try Policy.use(name)
            Log.mcp.notice("policy_use: \(name, privacy: .public) (config \(Store.activeConfig.name, privacy: .public))")
            var notes: [String] = []
            if let p = Settings.current.projectConfigURL, Settings.readJSON(p)["policy"] != nil {
                notes.append("the project at \(p.path) sets its own policy, which wins there")
            }
            if ProcessInfo.processInfo.environment["XQ_POLICY"] != nil { notes.append("XQ_POLICY is set for this server, which wins here") }
            return Answer(text: "using the policy \(name) (config \(Store.activeConfig.name))" + notes.map { ". Note: " + $0 }.joined(),
                          json: ["policy": name, "config": Store.activeConfig.name, "notes": notes])
        case "config_list":
            let active = Store.activeConfig.name
            let names = Store.configNames()
            return Answer(text: names.map { "\($0 == active ? "*" : " ") \($0)  \(Store.configURL(named: $0).path)" }.joined(separator: "\n"),
                          json: ["inUse": active, "configs": names.map { ["name": $0, "path": Store.configURL(named: $0).path] }])
        case "config_use":
            guard let name = a.string("name") else { throw ToolError("give a config name (see config_list)") }
            try Store.useConfig(name)
            Log.mcp.notice("config_use: \(name, privacy: .public)")
            return Answer(text: "using the config \(name) (\(Store.configURL(named: name).path))",
                          json: ["config": name, "path": Store.configURL(named: name).path])
        default:
            throw ToolError("unknown tool \(name)")
        }
    }

    static func steered(_ job: Job, _ text: String) -> Answer {
        let state = Store.readState()
        let position = state.waiting.firstIndex { $0.id == job.id }.map { $0 + 1 }
        return Answer(text: text + (position.map { " Place in the queue: \($0) of \(state.waiting.count)." } ?? ""),
                      json: ["job": jobJSON(job), "position": position as Any? ?? NSNull()])
    }

    // MARK: Answers (pure, for the tests)

    /// installed: the version of xq installed since this server started (nil while it is the same)
    static func status(_ snap: Snapshot, history: Int, installed: String? = nil, now: Date = Date()) -> Answer {
        let st = snap.state
        let r = snap.resources
        let waiting = st.waiting
        let room = snap.room
        var json: [String: Any] = [
            "machine": [
                "cores": r.cores, "busyCores": r.busyCores as Any? ?? NSNull(), "load1": r.load1,
                "availableGB": r.availableGB, "totalGB": r.totalGB,
                "memoryPressure": Resources.pressureWord(r.memoryPressure), "thermal": Resources.thermalWord(r.thermal),
                "buildCores": snap.buildCores, "ownCores": snap.ownCores, "text": r.text,
            ] as [String: Any],
            "version": XQVersion.current,
            "installedVersion": installed ?? XQVersion.current,
            "restartNeeded": installed != nil,
            "policy": Policy.name(snap.config),
            "config": Store.activeConfig.name,
            "slots": max(1, snap.config.slots),
            "slotText": snap.slotText,
            "room": ["fits": room.fits, "reason": room.reason, "text": snap.roomText] as [String: Any],
            // The same numbers as xq status and the menu bar: waiting is jobs plus waits for a simulator
            "counts": countsJSON(snap.counts),
            "running": st.running.map { jobJSON($0, in: snap, now: now) },
            "waiting": waiting.enumerated().map { i, j -> [String: Any] in
                var o = jobJSON(j, in: snap, now: now)
                o["position"] = i + 1
                let b: Scheduler.Blocker? = i == 0 ? snap.headBlocker : .ahead(waiting[0])
                o["blocker"] = b.map { blockerJSON($0, job: j) } ?? NSNull()
                return o
            },
            // Waits to borrow a simulator, listed under Waiting after the jobs
            "simulatorWaits": snap.simWaits.map { simWaitJSON($0, in: snap, now: now) },
            "outside": ProcTable.collapsed(snap.foreign).map {
                ["pid": Int($0.pid), "name": $0.displayName, "seconds": $0.elapsed, "command": $0.args] as [String: Any]
            },
            "recent": st.history.suffix(history).reversed().map(doneJSON),
        ]
        if !snap.sims.isEmpty { json["simulators"] = snap.notableSims.map { simJSON($0, in: snap) } }
        let version = "xq \(XQVersion.current) (MCP server)"
            + (installed.map { ", but xq was reinstalled since it started (now \($0)): restart the MCP server" } ?? "")
        return Answer(text: version + "\n" + Format.report(snap, history: history), json: json)
    }

    /// Why a job waits (nil: the head of the queue, or an ordinary job to come when nothing waits)
    static func explain(job id: Int?, state: State, procs: ProcTable, config: Config, resources: Resources,
                        now: Date = Date()) async throws -> Answer {
        let waiting = state.waiting
        var job: Job?
        if let id {
            guard let j = state.jobs.first(where: { $0.id == id }) else { throw ToolError(Control.missing(id, in: state)) }
            if j.phase == .running { throw ToolError("#\(id) \(j.label) is already running") }
            job = j
        } else {
            job = waiting.first
        }
        let name = Policy.name(config)
        let builtin = Scheduler.builtinRule(for: job, state: state, procs: procs, config: config, resources: resources, now: now)
        let ctx = Policy.context(job: job, state: state, procs: procs, config: config, resources: resources, builtin: builtin, now: now)
        // A script is asked about the job unless an admit or a hold already decides (the same as xq run)
        let outcome: Policy.Outcome = Policy.isCustom(config) && job?.decision == nil ? await Policy.decide(config: config, context: ctx) : .builtin
        let decided: Policy.Decision? = if case .decided(let d) = outcome { d } else { nil }
        var lines: [String] = []
        var json: [String: Any] = [
            "policy": [
                "name": name,
                "kind": Policy.isCustom(config) ? "script" : "built-in",
                "script": Policy.url(config)?.path as Any? ?? NSNull(),
                "answer": outcomeJSON(outcome),
            ] as [String: Any],
            "builtinRule": ["allow": builtin == nil, "reason": builtin?.text ?? ""] as [String: Any],
            "rules": """
                Always enforced: queue order (front moves a job ahead), --solo, the same DerivedData, simulator leases, \
                and a hold. Beyond slots, the policy decides whether there is room; an admit skips that check only.
                """,
            "ctx": ctx,
        ]
        if let job {
            let position = waiting.firstIndex { $0.id == job.id }.map { $0 + 1 } ?? 0
            let blocker = Scheduler.blocker(for: job.id, state: state, procs: procs, config: config, resources: { resources },
                                            policy: decided, now: now)
            json["job"] = jobJSON(job, now: now)
            json["position"] = position
            json["waiting"] = waiting.count
            json["blocker"] = blocker.map { blockerJSON($0, job: job) } ?? NSNull()
            lines.append("#\(job.id) \(job.label) (\(job.project)), place \(position) of \(waiting.count), waiting \(Format.since(job.created, now: now))")
            lines.append("now: " + (blocker.map { "waits: \($0.text)" } ?? "may start at its next check (every 2 s)"))
            if position > 1 {
                var front = state
                front.moveToFront(job.id)
                let atHead = Scheduler.blocker(for: job.id, state: front, procs: procs, config: config, resources: { resources },
                                               policy: decided, now: now)
                json["atHead"] = atHead.map { blockerJSON($0, job: job) } ?? NSNull()
                lines.append("at the head of the queue it would " + (atHead.map { "wait: \($0.text)" } ?? "start"))
            }
            if let d = job.decision { lines.append(d.text) }
        } else {
            json["job"] = NSNull()
            json["waiting"] = 0
            lines.append("nothing is waiting. For a job that comes now:")
        }
        lines.append("policy \(name): " + outcomeText(outcome, config: config))
        lines.append("built-in rule: " + (builtin.map { "wait: \($0.text)" } ?? "one more fits"))
        if let data = try? JSONSerialization.data(withJSONObject: ctx, options: [.prettyPrinted, .sortedKeys]) {
            lines.append("ctx:\n" + String(decoding: data, as: UTF8.self))
        }
        return Answer(text: lines.joined(separator: "\n"), json: json)
    }

    static func history(_ state: State, count: Int) -> Answer {
        let done = Array(state.history.suffix(count))
        return Answer(text: done.isEmpty ? "no history yet" : done.map(Format.historyLine).joined(separator: "\n"),
                      json: ["jobs": done.map(doneJSON)])
    }

    static func policies() -> Answer {
        let config = Store.config()
        let current = Policy.name(config)
        let choices = Policy.choices()
        let text = choices.map { "\($0.name == current ? "*" : " ") \($0.name)  [\($0.kind)]  \($0.summary)" }.joined(separator: "\n")
        return Answer(text: text, json: [
            "inUse": current,
            "agentTimeoutSeconds": config.agentTimeoutSeconds,
            "policies": choices.map { ["name": $0.name, "kind": $0.kind, "summary": $0.summary] },
        ])
    }

    // MARK: JSON

    static func iso(_ d: Date) -> String { d.formatted(.iso8601) }

    static func jobJSON(_ j: Job, now: Date = Date()) -> [String: Any] {
        var o: [String: Any] = [
            "id": j.id, "label": j.label, "project": j.project, "folder": j.cwd, "command": Format.command(j.argv),
            "phase": j.phase.rawValue, "simulators": j.sims, "solo": j.solo,
            "created": iso(j.created), "waitedSeconds": Int((j.started ?? now).timeIntervalSince(j.created)),
        ]
        if let s = j.started {
            o["started"] = iso(s)
            o["runningSeconds"] = Int(now.timeIntervalSince(s))
        }
        // A running take's pid is its owner (a shell or the agent); a waiting one's is the process that waits for it
        o[j.isTake ? (j.phase == .running ? "ownerPid" : "waiterPid") : "xqRunPid"] = Int(j.wrapperPid)
        if j.isTake {
            o["take"] = true
            if j.agentTake { o["agentTake"] = true }
            if !j.inside.isEmpty { o["inside"] = j.inside.map(Int.init) }
            if let u = j.until { o["until"] = iso(u) }
        }
        if let x = j.xcode { o["xcode"] = x.short }
        if j.allSims { o["allSimulators"] = true }
        if !j.notes.isEmpty { o["notes"] = j.notes.map { ["kind": $0.kind, "text": $0.text] } }
        if let u = j.usage, u.samples > 0 {
            o["usage"] = ["cores": u.cores, "gb": u.gb, "avgCores": u.avgCores, "peakGB": u.peakGB]
        }
        if let d = j.decision {
            o["decision"] = ["kind": d.kind.rawValue, "reason": d.reason as Any? ?? NSNull(), "by": d.by, "at": iso(d.at), "text": d.text]
        }
        return o
    }

    /// A job as status lists it: with the simulator loans it uses (Snapshot.loans(of:)), which are part of it
    static func jobJSON(_ j: Job, in snap: Snapshot, now: Date = Date()) -> [String: Any] {
        var o = jobJSON(j, now: now)
        let loans = snap.loans(of: j)
        if !loans.isEmpty {
            o["loans"] = loans.map { l -> [String: Any] in
                var o: [String: Any] = ["label": l.label, "name": l.name, "udid": l.udid]
                if let n = l.id { o["id"] = n }
                return o
            }
        }
        return o
    }

    /// Snapshot.Counts, under the names of its properties
    static func countsJSON(_ c: Snapshot.Counts) -> [String: Any] {
        ["running": c.running, "outside": c.outside, "waiting": c.waiting, "waitingJobs": c.waitingJobs,
         "waitingSimulators": c.waitingSimulators, "loans": c.loans, "loansWithJobs": c.loansWithJobs]
    }

    /// A wait to borrow a simulator: in status's `simulatorWaits`, and under its simulator's `waiting`. The blocker
    /// reads as sim_take says it (Lending.Step.why); admitWouldHelp when it waits only for room to boot it
    static func simWaitJSON(_ w: SimWait, in snap: Snapshot, now: Date = Date()) -> [String: Any] {
        var o: [String: Any] = [
            "id": w.id, "label": w.label, "since": iso(w.since), "waitedSeconds": Int(now.timeIntervalSince(w.since)),
            "simulator": ["name": w.name, "udid": w.udid], "position": Lending.place(of: w, in: snap.state).place,
        ]
        if let why = snap.simWaitSteps[w.id]?.why {
            o["blocker"] = ["kind": why.kind, "text": why.text, "admitWouldHelp": snap.simWaitNeedsRoom(w)] as [String: Any]
        }
        if w.admitted { o["admitted"] = true }
        if w.agent { o["agent"] = true }
        return o
    }

    static func blockerJSON(_ b: Scheduler.Blocker, job: Job) -> [String: Any] {
        ["kind": b.kind, "text": b.text, "admitWouldHelp": b.waitsForRoom(job) && !job.admitted]
    }

    static func doneJSON(_ d: Done) -> [String: Any] {
        var o: [String: Any] = ["id": d.id, "label": d.label, "project": d.project, "result": Format.status(d.status),
                                "ended": iso(d.ended)]
        o["exitStatus"] = d.status.map { Int($0) } as Any? ?? NSNull()
        if let s = d.started {
            o["started"] = iso(s)
            o["seconds"] = Int(d.ended.timeIntervalSince(s))
        }
        if let x = d.xcode { o["xcode"] = x }
        if let c = d.avgCores { o["avgCores"] = c }
        if let g = d.peakGB { o["peakGB"] = g }
        if let p = d.policy { o["policy"] = p }
        return o
    }

    static func simJSON(_ s: Sim, in snap: Snapshot) -> [String: Any] {
        var o: [String: Any] = ["name": s.name, "os": s.os, "udid": s.udid, "booted": s.booted]
        let line = Format.simLine(s, in: snap)
        o["status"] = line.range(of: "  ").map { String(line[$0.upperBound...]) } ?? line
        if let l = snap.lease(s.udid) {
            var lease: [String: Any] = ["label": l.label, "since": iso(l.since)]
            if let j = l.jobId { lease["job"] = j }
            if let u = l.until { lease["until"] = iso(u) }
            if let p = l.ownerPid { lease["ownerPid"] = Int(p) }
            if let n = l.id { lease["id"] = n }
            if l.agent { lease["agent"] = true }
            // The jobs that use this loan: it is part of them, not a piece of work of its own
            let users = snap.users(of: l)
            if !users.isEmpty { lease["usedBy"] = users.map(\.id) }
            o["lease"] = lease
        } else if let p = snap.simUsers[s.udid] {
            o["usedOutsideXq"] = ["pid": Int(p.pid), "name": p.displayName]
        }
        let waits = Lending.line(for: s.udid, in: snap.state)
        if !waits.isEmpty { o["waiting"] = waits.map { simWaitJSON($0, in: snap) } }
        return o
    }

    static func outcomeJSON(_ o: Policy.Outcome) -> [String: Any] {
        switch o {
        case .builtin: ["kind": "builtin"]
        case .decided(let d): ["kind": "decided", "allow": d.allow, "reason": d.reason]
        case .failed(let why): ["kind": "failed", "error": why]
        }
    }

    static func outcomeText(_ o: Policy.Outcome, config: Config) -> String {
        switch o {
        case .decided(let d): d.allow ? "one more fits" + (d.reason.isEmpty ? "" : " (\(d.reason))") : "wait: \(d.reason)"
        case .failed(let why): "failed: \(why) (the built-in rule decides)"
        case .builtin:
            if Policy.byAgent(config) {
                "an agent or a person admits each job, and each simulator to boot for a loan, beyond slots"
                    + (config.agentTimeoutSeconds > 0 ? String(format: " (the built-in rule decides after %g s)", config.agentTimeoutSeconds) : "")
            } else if Policy.isCustom(config) {
                "not asked (the job is admitted or held), or it returned nothing (the built-in rule decides)"
            } else {
                "built-in (see the built-in rule below)"
            }
        }
    }

    /// Any JSON object as an MCP value
    static func value(_ o: [String: Any]) throws -> Value {
        let data = try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
        return try JSONDecoder().decode(Value.self, from: data)
    }

    // MARK: Arguments

    struct Arguments {
        var values: [String: Value]

        init(_ values: [String: Value]) { self.values = values }

        func int(_ key: String) -> Int? {
            switch values[key] {
            case .int(let i)?: i
            case .double(let d)? where d.rounded() == d: Int(d)
            case .string(let s)?: Int(s.trimmingCharacters(in: CharacterSet(charactersIn: "# ")))
            default: nil
            }
        }

        func string(_ key: String) -> String? {
            guard case .string(let s)? = values[key] else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }

        func bool(_ key: String) -> Bool? {
            switch values[key] {
            case .bool(let b)?: b
            case .string(let s)?: ["true", "yes", "1"].contains(s.lowercased()) ? true : ["false", "no", "0"].contains(s.lowercased()) ? false : nil
            default: nil
            }
        }

        func job() throws -> Int {
            guard let id = int("job") else { throw ToolError("give the job number (see status)") }
            return id
        }

        func optionalJob() throws -> Int? {
            guard values["job"] != nil, values["job"] != .null else { return nil }
            return try job()
        }

        /// For the log
        var summary: String {
            values.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
        }
    }
}
