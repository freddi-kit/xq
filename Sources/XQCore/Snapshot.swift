import Foundation

/// Current status (shown by xq status and the menu bar app)
public struct Snapshot: Sendable {
    public var state: State
    public var config: Config
    /// Watched processes running outside xq
    public var foreign: [Proc]
    /// Watched processes among the descendants of running jobs (xcodebuild running inside them)
    public var inside: [Int: [Proc]]
    public var sims: [Sim]
    /// Simulators used by processes outside xq
    public var simUsers: [String: Proc]
    public var resources: Resources
    public var taken: Date
    /// Cores used by jobs running inside xq
    public var ownCores: Double = 0
    /// Cores used by builds and simulators
    public var buildCores: Double = 0
    /// What the custom policy said about the next job
    public var policy: Policy.Outcome = .builtin
    /// Why the head of the queue waits (nil: it starts at its next check, or nothing waits)
    public var headBlocker: Scheduler.Blocker?
    /// What counts against slots: running jobs plus watched programs outside xq
    public var occupied = 0
    /// Why each wait to borrow a simulator waits (Lending.blocker), by number. A wait missing here is lent at its next check
    public var simWaitSteps: [Int: Lending.Step] = [:]

    /// The process table this snapshot was made from (reused for idle simulator shutdown)
    public var procs = ProcTable([])

    /// What gave no answer within its time limit (Probes.Limits). The snapshot then shows what it has, and says so:
    /// no CPU value, no processes (nothing counts as running outside xq, and nothing was tidied), the kept list of
    /// simulators (simsAsOf), the built-in rule instead of the policy script, the state as it is, not tidied
    public var late: Set<Probes.Probe> = []
    /// What the caller chose not to ask (xq status --fast)
    public var skipped: Set<Probes.Probe> = []
    /// Set when sims is not this snapshot's own list but the kept one (SimCache): when that one was asked for
    public var simsAsOf: Date?

    /// Reads for display: cleans up, then reads. Every probe has a time limit (Probes.Limits), and they run side by
    /// side, so this returns within a few seconds whatever happens; what is missing is in `late`.
    /// sims: whether to call simctl (a little slow).
    /// light: skip the CPU measurement and the policy (for the menu bar icon while the menu is closed).
    /// policy: whether to ask the policy about the next job (commands that do not show it skip it).
    /// fast: skip the CPU measurement, simctl (the kept list is shown) and the policy.
    /// unlimited: no time limits and no kept list. For a caller that acts on the answer (xq wait, xq sim tidy): it
    /// waits for ps and simctl themselves, as before.
    /// The policy is asked after the lock is released, so a slow script never blocks the queue
    public static func take(sims includeSims: Bool = true, previousSims: [Sim] = [], light: Bool = false,
                            policy: Bool? = nil, fast: Bool = false, unlimited: Bool = false) async -> Snapshot {
        let probes = Probes.current
        let limits: Probes.Limits? = unlimited ? nil : probes.limits
        let asked = Date()
        var late: Set<Probes.Probe> = []
        var took: [String] = []
        async let measuring = light || fast ? nil : Probes.timed(.cpu, limits?.cpu, probes.cpu)
        async let listing = includeSims && !fast ? Probes.timed(.simulators, limits?.simulators, probes.simulators) : nil
        let table = await Probes.timed(.processes, limits?.processes, probes.processes)
        took.append("ps \(table.ms) ms")
        // Without a process table nothing is known to be dead: tidy then only ends what ran out of time
        let procs = table.value ?? ProcTable([])
        if table.value == nil || table.value?.failed == true { late.insert(.processes) }
        var machine = Resources.current()
        if let cpu = await measuring {
            took.append("CPU sample \(cpu.ms) ms")
            // The sample joins the last minute of samples (CPUHistory), which the status shows next to it
            if let r = cpu.value { machine = CPUHistory.keep(r) } else { late.insert(.cpu) }
        }
        let locking = ContinuousClock.now
        var tidied: State?
        do {
            tidied = try await Store.update(within: limits?.lock) { s -> State in
                Scheduler.tidy(&s, procs: procs)
                return s
            }
            if tidied == nil {
                late.insert(.lock)
                Log.probes.notice("\(Probes.what(.lock), privacy: .public) was not free in time: showing the state as it is, not tidied")
            }
        } catch {
            // The state folder cannot be written (it is read as it is), as before
        }
        took.append("lock and tidy \(Int((ContinuousClock.now - locking) / .milliseconds(1))) ms")
        let state = tidied ?? Store.readState()
        var sims = previousSims
        var simsAsOf: Date?
        let list = await listing
        if let list {
            took.append("simctl \(list.ms) ms")
            if list.value == nil { late.insert(.simulators) }
        }
        if includeSims {
            if let listed = list?.value {
                sims = listed
                if !unlimited { SimCache.store(listed, at: asked) }
            } else if !unlimited, let kept = SimCache.read() {
                sims = kept.sims
                simsAsOf = kept.at
            }
        }
        // A script that gives no answer in time: the built-in rule is shown instead
        var silent = false
        let limit = limits?.policy
        let ask = { (c: Config, ctx: [String: Any]) async -> Policy.Outcome in
            if let o = await Policy.decide(config: c, context: ctx, within: limit, ask: probes.policy) { return o }
            silent = true
            return .failed("no answer within \(Format.seconds(limit ?? .zero))")
        }
        let asking = ContinuousClock.now
        let evaluate = (policy ?? !light) && !fast
        var snap = await make(state: state, config: Store.config(), procs: procs, sims: sims, resources: machine,
                              evaluatePolicy: evaluate, ask: ask)
        if evaluate, Policy.isCustom(snap.config) { took.append("policy \(Int((ContinuousClock.now - asking) / .milliseconds(1))) ms") }
        if silent {
            late.insert(.policy)
            Log.probes.notice("\(Probes.what(.policy), privacy: .public) gave no answer in time: showing the built-in rule")
        }
        snap.procs = procs
        snap.late = late
        snap.skipped = fast ? [.cpu, .simulators, .policy] : []
        snap.simsAsOf = simsAsOf
        Log.probes.debug("snapshot: \(took.joined(separator: ", "), privacy: .public)")
        return snap
    }

    public static func make(state: State, config: Config, procs: ProcTable, sims: [Sim], resources: Resources = .current(),
                            evaluatePolicy: Bool = true, now: Date = Date(),
                            ask: ((Config, [String: Any]) async -> Policy.Outcome)? = nil) async -> Snapshot {
        // Optional (so escaping) rather than a non-escaping async closure with a default: Swift 6.2 (Xcode 26)
        // miscompiles that one, and the call crashed in the task allocator
        let ask = ask ?? { await Policy.decide(config: $0, context: $1) }
        let foreign = procs.foreign(watch: config.watch, managedRoots: Scheduler.managedRoots(state), waiters: Scheduler.waiters(state))
        var inside: [Int: [Proc]] = [:]
        for j in state.running {
            var seen = Set<Int32>()
            inside[j.id] = j.roots.flatMap { procs.descendants(of: $0) }
                .filter { seen.insert($0.pid).inserted && $0.names.contains(where: config.watch.contains) }
        }
        var policy = Policy.Outcome.builtin
        let head = state.waiting.first
        if evaluatePolicy, Policy.isCustom(config) {
            let job = head
            let builtin = Scheduler.builtinRule(for: job, state: state, procs: procs, config: config, resources: resources, now: now)
            policy = await ask(config, Policy.context(job: job, state: state, procs: procs, config: config,
                                                      resources: resources, builtin: builtin, now: now))
        }
        // An admit or a hold of the head wins over the policy's answer (Scheduler.blocker)
        let decided: Policy.Decision? = if case .decided(let d) = policy { d } else { nil }
        let headBlocker = head.flatMap {
            Scheduler.blocker(for: $0.id, state: state, procs: procs, config: config, resources: { resources }, policy: decided, now: now)
        }
        // Each wait for a simulator; a script is asked about booting one only when that is all it waits for
        var simWaitSteps: [Int: Lending.Step] = [:]
        if !sims.isEmpty {
            for w in state.simWaits {
                var decided: Policy.Decision?
                if evaluatePolicy, Policy.isCustom(config), !w.admitted, Scheduler.boots(w, sims: sims),
                   Scheduler.simWaitBlocker(w, state: state, procs: procs, config: config, sims: sims, resources: { resources }) == nil {
                    let builtin = Scheduler.builtinBootRule(for: w, state: state, procs: procs, config: config, sims: sims,
                                                            resources: resources, now: now)
                    let ctx = Policy.context(boot: w, state: state, procs: procs, config: config, resources: resources,
                                             builtin: builtin, now: now)
                    if case .decided(let d) = await ask(config, ctx) { decided = d }
                }
                simWaitSteps[w.id] = Lending.blocker(w, state: state, procs: procs, config: config, sims: sims,
                                                     resources: { resources }, policy: decided, now: now)
            }
        }
        return Snapshot(state: state, config: config, foreign: foreign, inside: inside, sims: sims,
                        simUsers: Sims.usedBy(foreign, sims: sims), resources: resources, taken: now,
                        ownCores: Scheduler.ownCores(state: state, procs: procs),
                        buildCores: Scheduler.buildCores(state: state, procs: procs, foreignRoots: procs.roots(of: foreign)),
                        policy: policy, headBlocker: headBlocker,
                        occupied: state.running.count + procs.roots(of: foreign).count, simWaitSteps: simWaitSteps)
    }

    /// Why wait w waits, for people (Lending.Step.why): nil when it is lent at its next check
    public func simWaitText(_ w: SimWait) -> String? { simWaitSteps[w.id]?.why?.text }

    /// Whether wait w waits only for room to boot its simulator, which an admit would skip (the menu's Admit)
    public func simWaitNeedsRoom(_ w: SimWait) -> Bool {
        if case .room? = simWaitSteps[w.id] { true } else { false }
    }

    /// No job runs or waits, and nothing runs outside xq. Waits to borrow a simulator and loans do not count here
    /// (xq wait and xq sim tidy go by this); counts has them. Never while the process table is unknown: a build outside
    /// xq may be running
    public var idle: Bool { state.jobs.isEmpty && foreign.isEmpty && !late.contains(.processes) }

    /// The machine line: says so when the CPU sample gave no answer in time
    public var machineText: String {
        (late.contains(.cpu) ? "CPU unknown (took too long), " : "") + resources.text
    }

    /// Set while the process table is unknown: what runs outside xq, and so whether one more job fits, is not known
    public var processesNote: String? {
        late.contains(.processes) ? "unknown (ps took too long)" : nil
    }

    /// Set when there is no list of simulators at all, made just now or kept: why
    public var noSimsText: String? {
        if late.contains(.simulators) { return "unknown (simctl took too long)" }
        return skipped.contains(.simulators) ? "not listed" : nil
    }

    /// Set when sims is not a list made just now: how old the kept list is, and why it is shown
    public var simsNote: String? {
        let why = late.contains(.simulators) ? "simctl took too long" : nil
        let age = simsAsOf.map { "as of \(Format.since($0, now: taken)) ago" }
        let parts = [age, why].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// How many things run and wait: one set of numbers for xq status, the menu bar (its header, icon and section
    /// titles) and the MCP tool status. A simulator loan that a job uses (State.uses) is part of that job, not one
    /// more thing, so `running` is the number of pieces of work under way
    public struct Counts: Codable, Equatable, Sendable {
        /// Running jobs and turns
        public var running = 0
        /// Programs running outside xq, as they are listed (a script and its subshells are one)
        public var outside = 0
        /// Everything that waits: waitingJobs + waitingSimulators
        public var waiting = 0
        /// Waiting jobs and turns
        public var waitingJobs = 0
        /// Waits to borrow a simulator (xq sim take, the MCP tool sim_take)
        public var waitingSimulators = 0
        /// Simulator loans without a job that no job uses: each is someone's work of its own
        public var loans = 0
        /// Simulator loans that a job uses: counted with that job
        public var loansWithJobs = 0

        public init() {}

        /// What the menu bar counts as running: the jobs, and one more while anything runs outside xq
        public var busy: Int { running + (outside > 0 ? 1 : 0) }
    }

    public var counts: Counts {
        var c = Counts()
        c.running = state.running.count
        c.outside = ProcTable.collapsed(foreign).count
        c.waitingJobs = state.waiting.count
        c.waitingSimulators = state.simWaits.count
        c.waiting = c.waitingJobs + c.waitingSimulators
        let loans = state.loans
        c.loansWithJobs = loans.filter { !users(of: $0).isEmpty }.count
        c.loans = loans.count - c.loansWithJobs
        return c
    }

    /// The waits to borrow a simulator, in the order they are listed under Waiting, after the jobs: by number (who
    /// came first). Each simulator has its own line, so this is not an order of service
    public var simWaits: [SimWait] { state.simWaits.sorted { $0.id < $1.id } }

    /// The simulator loans job uses, shown with it (State.uses)
    public func loans(of job: Job) -> [Lease] { state.loans(usedBy: job) }

    /// The jobs that use a simulator loan, shown with it (State.uses)
    public func users(of loan: Lease) -> [Job] { state.users(of: loan) }

    /// Simulators worth showing: booted, leased or waited for, in use outside xq, or named in the settings
    public var notableSims: [Sim] {
        let leased = Set(state.leases.map(\.udid) + state.simWaits.map(\.udid))
        let listed = Set(config.neverUse + config.keepBooted)
        return sims.filter { $0.booted || leased.contains($0.udid) || simUsers[$0.udid] != nil || listed.contains($0.udid) }
    }

    public func lease(_ udid: String) -> Lease? { state.leases.first { $0.udid == udid } }

    /// Whether it can be shut down by hand now: booted, and nobody has it, asked for it or waits for it (Sims.shutdownNow)
    public func canShutDown(_ sim: Sim) -> Bool {
        sim.booted && Scheduler.shutdownBlocker(sim.udid, state: state, config: config) == nil
    }

    /// Slot summary, e.g. "limit 2 (automatic: 10 cores ÷ 4 cores per job)"
    public var slotText: String {
        slotsAndPolicyText + (config.maxBootedSimulators.map { "; at most \($0) simulators booted" } ?? "")
    }

    private var slotsAndPolicyText: String {
        if let label = Policy.label(config) { return "policy: \(label) (it decides beyond slots \(max(1, config.slots)))" }
        if Policy.byAgent(config) {
            let t = config.agentTimeoutSeconds
            return "policy: agent (an agent or a person admits each job, and each simulator to boot for a loan, beyond slots \(max(1, config.slots))"
                + (t > 0 ? String(format: ", or the built-in rule after %g s)", t) : ")")
        }
        let c = Planner.capacity(config: config, resources: resources, history: state.history)
        return "limit \(c.slots) (\(c.why))"
    }

    /// Whether the next job (the head of the queue, or an ordinary job if none) could be admitted as one more
    public var roomText: String {
        if let unknown = processesNote { return "room for one more: " + unknown }
        if let free = freeSlotText { return "room for one more (\(free))" }
        if Policy.byAgent(config) { return agentRoomText }
        let name = Policy.label(config) ?? ""
        switch policy {
        case .decided(let d): return d.allow ? "room for one more (\(name)\(d.reason.isEmpty ? "" : ": " + d.reason))" : "no room for one more: \(d.reason) (\(name))"
        case .failed(let why): return "policy failed: \(why) (using the built-in rule). " + builtinRoomText
        case .builtin: return builtinRoomText
        }
    }

    /// Whether one more job fits, and why (short, for the menu)
    public var room: (fits: Bool, reason: String) {
        if processesNote != nil { return (false, "ps took too long: what is running is unknown") }
        if let free = freeSlotText { return (true, free) }
        if Policy.byAgent(config) {
            if let head = state.waiting.first, head.admitted { return (true, "#\(head.id) is admitted") }
            return (false, "an agent or a person admits each job, and each simulator to boot for a loan, beyond slots (xq admit, or the MCP tool admit)")
        }
        switch policy {
        case .decided(let d): return (d.allow, d.reason)
        case .failed(let why): return (false, "policy failed: \(why)")
        case .builtin:
            if let full = fullText { return (false, full) }
            let e = Planner.estimate(for: state.waiting.first, history: state.history, config: config, resources: resources)
            if let why = Planner.shortage(e, config: config, resources: resources, ownCores: ownCores, buildCores: buildCores) { return (false, why) }
            return (true, e.text)
        }
    }

    /// Set while fewer than slots are busy: the next job starts without asking the policy
    var freeSlotText: String? {
        let slots = max(1, config.slots)
        return occupied < slots ? "\(occupied) of \(slots) slots in use" : nil
    }

    /// "One more" under the agent policy
    var agentRoomText: String {
        if let b = headBlocker, case .awaitingAgent = b { return "no room for one more: " + b.text }
        if let head = state.waiting.first, head.admitted { return "#\(head.id) is admitted, so the room check is skipped" }
        return "one more starts when an agent or a person admits it (xq admit, or the MCP tool admit)"
    }

    /// Set when the most jobs at once (maxSlots, or the automatic limit) are running: no more start, whatever the
    /// machine says (as Scheduler.roomBlocker decides)
    var fullText: String? {
        let top = Planner.capacity(config: config, resources: resources, history: state.history).slots
        return occupied >= top ? "\(occupied) of at most \(top) jobs at once are running" : nil
    }

    /// "One more" under the built-in rule
    var builtinRoomText: String {
        if let full = fullText { return "no room for one more: " + full }
        let e = Planner.estimate(for: state.waiting.first, history: state.history, config: config, resources: resources)
        if let why = Planner.shortage(e, config: config, resources: resources, ownCores: ownCores, buildCores: buildCores) { return "no room for one more: " + why }
        let used = Planner.bySims(config) ? "" : Planner.buildsOnly(config)
            ? String(format: "builds and simulators use %.1f/%g cores, ", buildCores, Planner.coreLimit(config, resources)) : ""
        return "room for one more (\(used)\(e.text))"
    }
}

/// Formatting into text
public enum Format {
    public static func duration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s) sec" }
        if s < 3_600 { return "\(s / 60) min" }
        return "\(s / 3_600) h \(s % 3_600 / 60) min"
    }

    /// A time limit: "4 s", "0.5 s"
    public static func seconds(_ d: Duration) -> String {
        String(format: "%g s", Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
    }

    public static func since(_ d: Date?, now: Date = Date()) -> String {
        guard let d else { return "" }
        return duration(Int(now.timeIntervalSince(d)))
    }

    /// A command line, quoting arguments that contain spaces
    public static func command(_ argv: [String]) -> String {
        argv.map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
    }

    /// The gist of a command line for small spaces: the program name, the project or scheme, and the xcodebuild actions.
    /// Never cut in the middle
    public static func brief(_ args: String) -> String {
        let t = args.split(separator: " ").map(String.init)
        guard let first = t.first else { return "" }
        var out = [(first as NSString).lastPathComponent]
        let named = ["-scheme", "-project", "-workspace", "-target"]
        var i = 1
        while i < t.count {
            if named.contains(t[i]), i + 1 < t.count {
                out.append("\(t[i]) \((t[i + 1] as NSString).lastPathComponent)")
                i += 2
                continue
            }
            if XcodeAction.all.contains(t[i]) { out.append(t[i]) }
            i += 1
        }
        if out.count == 1, t.count > 1 { out.append(contentsOf: t.dropFirst().prefix(3).map { ($0 as NSString).lastPathComponent }) }
        return out.joined(separator: " ")
    }

    /// The status recorded for a take that ran out of time
    public static let timeRanOut: Int32 = -2

    /// "succeeded", "failed (65)", "stopped (SIGTERM)", "failed (SIGSEGV)", "cancelled", "xq run died", "ran out of time".
    /// signal is the one reported for the command, if it was ended by one; an exit status 128 + N from a shell is read as
    /// a stop by signal N when N is one of Signals.stops
    public static func status(_ code: Int32?, signal: Int32? = nil) -> String {
        guard let c = code else { return "cancelled" }
        switch c {
        case 0: return "succeeded"
        case -1: return "xq run died"
        case timeRanOut: return "ran out of time"
        default:
            guard let sig = Signals.ended(status: c, signal: signal), let name = Signals.name(sig) else { return "failed (\(c))" }
            return Signals.isStop(sig) ? "stopped (SIG\(name))" : "failed (SIG\(name))"
        }
    }

    public static func status(_ d: Done) -> String { status(d.status, signal: d.signal) }

    /// Seconds until the menu bar app shuts sim down as unused (Scheduler.idleSims), nil if it is not counting down
    static func idleLeft(_ sim: Sim, in snap: Snapshot) -> Int? {
        guard sim.booted, snap.config.idleShutdownMinutes > 0, let since = snap.state.simIdleSince[sim.udid] else { return nil }
        return max(0, Int(Double(snap.config.idleShutdownMinutes) * 60 - Date().timeIntervalSince(since)))
    }

    /// After "Waiting:": everything that waits, and what it is made of once a wait for a simulator is among it
    /// ("2 (1 job, 1 simulator)"). "none" when nothing waits
    public static func waiting(_ c: Snapshot.Counts) -> String {
        guard c.waiting > 0 else { return "none" }
        guard c.waitingSimulators > 0 else { return "\(c.waiting)" }
        let parts = [plural(c.waitingJobs, "job"), plural(c.waitingSimulators, "simulator")].compactMap { $0 }
        return "\(c.waiting) (\(parts.joined(separator: ", ")))"
    }

    /// "2 jobs", "1 simulator"; nil for none
    public static func plural(_ n: Int, _ word: String) -> String? { n > 0 ? "\(n) \(word)\(n == 1 ? "" : "s")" : nil }

    /// The menu's header: "2 running · 2 waiting", or "Idle". Short, so that it is never cut off
    public static func summary(_ c: Snapshot.Counts) -> String {
        if c.busy + c.waiting == 0 { return "Idle" }
        return [c.busy > 0 ? "\(c.busy) running" : nil, c.waiting > 0 ? "\(c.waiting) waiting" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// Next to the menu bar icon: "2" running, "2+2" running and waiting, nothing when idle
    public static func badge(_ c: Snapshot.Counts) -> String {
        if c.busy + c.waiting == 0 { return "" }
        return c.waiting > 0 ? "\(c.busy)+\(c.waiting)" : "\(c.busy)"
    }

    /// A simulator loan on the line of the job that uses it: "iPhone 17e (uses loan #470)"
    public static func loanUse(_ l: Lease) -> String { "\(l.name) (uses loan \(l.id.map { "#\($0)" } ?? l.label))" }

    /// A job on the line of the loan it uses: "#472 MyApp UI tests", with "(waiting)" until it starts
    static func user(_ j: Job) -> String { "#\(j.id) \(j.label)" + (j.phase == .waiting ? " (waiting)" : "") }

    /// A wait to borrow a simulator under Waiting: its number and label, how long it has waited and for which
    /// simulator (with its place when others wait for the same one), then why it waits and its admit
    public static func simWaitLines(_ w: SimWait, in snap: Snapshot, now: Date = Date()) -> [String] {
        let place = Lending.place(of: w, in: snap.state)
        var out = ["#\(w.id) \(w.label)  waiting \(since(w.since, now: now)) for \(w.name)"
            + (place.of > 1 ? " (place \(place.place) of \(place.of))" : "")]
        if let why = snap.simWaitText(w) { out.append("    why: \(why)") }
        if let d = w.decision { out.append("    \(d.text)") }
        return out
    }

    public static func simLine(_ sim: Sim, in snap: Snapshot) -> String {
        var tags: [String] = [sim.booted ? "booted" : "shut down"]
        if snap.config.neverLends(sim.udid) { tags.append("never lent") }
        if snap.config.keepBooted.contains(sim.udid) { tags.append("kept booted") }
        if let l = snap.lease(sim.udid) {
            tags.append("lent to \(l.holder)" + (l.until.map { " (ends in \(duration(max(0, Int($0.timeIntervalSinceNow)))))" } ?? ""))
            // A loan that a job uses is part of that job
            let users = snap.users(of: l)
            if !users.isEmpty { tags.append("used by " + users.map(user).joined(separator: ", ")) }
            // Its holder's job only waits: how long until it is shut down (the job boots it when it starts)
            if snap.config.idleShutdownWhileWaiting, Scheduler.waitingHolds(snap.state)[sim.udid] != nil,
               let left = idleLeft(sim, in: snap) {
                tags.append("shutdown in \(duration(left)) while its job waits")
            }
        } else if let p = snap.simUsers[sim.udid] {
            tags.append("outside xq: \(p.displayName) pid \(p.pid)")
        } else if !snap.config.neverLends(sim.udid) {
            tags.append("free")
            // Unused: how long until it is shut down (the menu bar app shuts it down)
            if let left = idleLeft(sim, in: snap) { tags.append("shutdown in \(duration(left))") }
        }
        let line = Lending.line(for: sim.udid, in: snap.state)
        if !line.isEmpty {
            tags.append("waiting: " + line.map { w in
                "#\(w.id) \(w.label)" + (snap.simWaitNeedsRoom(w) ? " (\(snap.simWaitText(w) ?? ""))" : "")
            }.joined(separator: ", "))
        }
        return "\(sim.name) (\(sim.os)) \(sim.udid.prefix(8))  " + tags.joined(separator: ", ")
    }

    /// Body of xq status. admitLine: start with what waits for an admit (under the agent policy)
    public static func report(_ snap: Snapshot, history: Int = 5, admitLine: Bool = true) -> String {
        var out: [String] = []
        let st = snap.state
        if admitLine, let line = AdmitWaits.line(snap) { out.append(line) }
        out.append("Machine: \(snap.machineText)")
        for n in snap.resources.cpuNotes { out.append("  \(n)") }
        out.append("  \(snap.slotText)")
        out.append("  \(snap.roomText)")
        let counts = snap.counts
        // A loan a job uses is on the job's line, so that one piece of work reads as one
        let loans = { (j: Job) in snap.loans(of: j).map { "  " + loanUse($0) }.joined() }
        out.append("Running: " + (counts.running == 0 ? "none" : "\(counts.running)"))
        for j in st.running {
            // A take runs no command: its pid is its owner's (the shell or the agent that holds it)
            let pid = j.isTake ? "owner pid \(j.wrapperPid)" : "pid \(j.childPid.map(String.init) ?? "-")"
            out.append("  #\(j.id) \(j.label) (\(j.project))  \(since(j.started))  \(pid)" + (j.xcode.map { "  \($0.short)" } ?? "")
                + (j.solo ? "  solo" : "") + loans(j))
            if j.isTake {
                let left = j.until.map { ", ends in \(duration(max(0, Int($0.timeIntervalSinceNow))))" } ?? ""
                out.append("      a turn taken without a command (give it back with xq give \(j.id))\(left)")
            } else {
                out.append("      \(command(j.argv))")
            }
            for n in j.notes { out.append("      \(n.line)") }
            if let u = j.usage, u.samples > 0 {
                out.append(String(format: "      usage: now %.1f cores, %.1f GB (avg %.1f cores, peak %.1f GB)", u.cores, u.gb, u.avgCores, u.peakGB))
            }
            for p in ProcTable.collapsed(snap.inside[j.id] ?? []) { out.append("      └ \(p.displayName) pid \(p.pid)  \(duration(p.elapsed))") }
        }
        out.append("Waiting: " + waiting(counts))
        for (i, j) in st.waiting.enumerated() {
            out.append("  #\(j.id) \(j.label) (\(j.project))  waiting \(since(j.created))" + (j.xcode.map { "  \($0.short)" } ?? "")
                + (j.solo ? "  solo" : "") + loans(j))
            let why = i == 0 ? snap.headBlocker : nil
            if let why { out.append("      why: \(why.text)") }
            if let d = j.decision, why?.kind != "held" { out.append("      \(d.text)") }
            for n in j.notes { out.append("      \(n.line)") }
        }
        // Then the waits to borrow a simulator: each simulator has its own line, apart from the queue of jobs
        for w in snap.simWaits { out += simWaitLines(w, in: snap).map { "  " + $0 } }
        if let unknown = snap.processesNote { out.append("Running outside xq: \(unknown)") }
        if !snap.foreign.isEmpty {
            out.append("Running outside xq:")
            for p in ProcTable.collapsed(snap.foreign) { out.append("  \(p.displayName) pid \(p.pid)  \(duration(p.elapsed))  \(p.args)") }
        }
        let sims = snap.notableSims
        if !sims.isEmpty {
            out.append("Simulators" + (snap.simsNote.map { " (\($0))" } ?? "") + ":")
            for s in sims { out.append("  " + simLine(s, in: snap)) }
        } else if snap.sims.isEmpty, let none = snap.noSimsText {
            out.append("Simulators: \(none)")
        }
        let recent = st.history.suffix(history).reversed()
        if !recent.isEmpty {
            out.append("Recent:")
            for d in recent {
                let took = d.started.map { duration(Int(d.ended.timeIntervalSince($0))) } ?? "-"
                out.append("  #\(d.id) \(d.label) (\(d.project))  \(status(d))  \(took)")
            }
        }
        return out.joined(separator: "\n")
    }

    /// One line of xq history
    public static func historyLine(_ d: Done) -> String {
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        let took = d.started.map { duration(Int(d.ended.timeIntervalSince($0))) } ?? "-"
        let used = d.avgCores.map { c in String(format: "  avg %.1f cores, peak %.1f GB", c, d.peakGB ?? 0) } ?? ""
        let policy = d.policy.map { "  policy \($0)" } ?? ""
        return "#\(d.id)  \(f.string(from: d.ended))  \(status(d))  \(took)  \(d.label) (\(d.project))"
            + (d.xcode.map { "  \($0)" } ?? "") + used + policy
    }
}
