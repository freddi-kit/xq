import Foundation
import JavaScriptCore
import os

/// A custom policy: a JavaScript file named by policy in config.json.
/// The script's decide(ctx) decides whether to admit one more job (when going beyond slots, which may always run).
/// First come, first served, one job per project, and simulator leases are enforced by xq (a policy cannot change them)
public enum Policy {
    /// What the script decided
    public struct Decision: Equatable, Sendable {
        public var allow: Bool
        public var reason: String

        public init(allow: Bool, reason: String) {
            self.allow = allow
            self.reason = reason
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// No policy, or decide returned nothing: use the built-in rule
        case builtin
        case decided(Decision)
        /// Could not be read or threw an error: use the built-in rule
        case failed(String)
    }

    /// Built-in policies (Swift, in Planner)
    public static let builtins: [(name: String, summary: String)] = [
        ("cores", "CPU cores: one more when the estimated cores fit (squeeze, coreLimit, cpuScope). The default"),
        ("sims", "count of jobs from memory; checks free memory, memory pressure, heat and ramp-up, not CPU"),
        ("agent", "an agent (MCP tool admit) or a person (xq admit) admits each job, and each simulator to boot for a loan, beyond slots"),
    ]

    /// The built-in policy that waits for an agent or a person to admit each job beyond slots
    public static let agent = "agent"

    /// Whether the policy in use is agent
    public static func byAgent(_ c: Config) -> Bool { name(c) == agent }

    /// The policy in use: XQ_POLICY, then the config's policy, then "cores"
    public static func name(_ c: Config) -> String {
        guard let p = c.policy, !p.isEmpty else { return "cores" }
        return p
    }

    /// The script of the policy in use (nil for a built-in policy). See Settings.policyURL for how names are found
    public static func url(_ c: Config) -> URL? { url(named: name(c)) }

    public static func url(named n: String, settings: Settings = .current) -> URL? {
        if builtins.contains(where: { $0.name == n }) { return nil }
        return settings.policyURL(named: n)
    }

    /// Whether a script decides instead of a built-in rule
    public static func isCustom(_ c: Config) -> Bool { url(c) != nil }

    /// The policy as shown next to its answers: the script's file name. nil for a built-in policy
    public static func label(_ c: Config) -> String? { url(c)?.lastPathComponent }

    /// A name typed on the command line: a .js file that exists from here becomes an absolute path
    public static func normalize(_ n: String) -> String {
        let path = (n as NSString).expandingTildeInPath
        guard path.hasSuffix(".js"), !path.hasPrefix("/") else { return path }
        let here = FileManager.default.currentDirectoryPath + "/" + path
        return FileManager.default.fileExists(atPath: here) ? here : path
    }

    /// One policy that can be chosen
    public struct Choice: Equatable, Sendable {
        public var name: String
        /// "built-in", or where the script was found ("project", "user" or "bundled")
        public var kind: String
        public var summary: String
    }

    /// Built-in policies, then every script that can be chosen by name (the summary is the script's first comment line)
    public static func choices(settings: Settings = .current) -> [Choice] {
        var out = builtins.map { Choice(name: $0.name, kind: "built-in", summary: $0.summary) }
        for script in settings.policyScripts() {
            let name = script.name
            let src = (try? String(contentsOf: script.url, encoding: .utf8)) ?? ""
            let first = src.split(separator: "\n").first.map(String.init) ?? ""
            var summary = first.hasPrefix("//") ? first.dropFirst(2).trimmingCharacters(in: .whitespaces) : ""
            if summary.hasPrefix(name) { summary = String(summary.dropFirst(name.count)).trimmingCharacters(in: CharacterSet(charactersIn: " —-:")) }
            out.append(Choice(name: name, kind: script.kind, summary: summary))
        }
        return out
    }

    /// Use a policy: written to "policy" of the config in use, or of `file` (a project's .xq/config.json)
    public static func use(_ n: String, in file: URL? = nil) throws {
        let n = normalize(n)
        if let url = url(named: n), !FileManager.default.fileExists(atPath: url.path) {
            throw XQError.usage("no policy named \(n) (\(url.path) does not exist; see xq policy list)")
        }
        // In the user's config, cores is the default and needs no key. A project writes it to override the user's choice
        try Store.setConfigValue("policy", file == nil && n == "cores" ? nil : n, in: file)
    }

    /// Asks the policy in use: runs its script. .builtin for a built-in policy.
    /// Call it before taking the state lock, so a slow script never blocks other xq processes.
    /// It is async so that a policy may one day wait for an answer from elsewhere
    public static func decide(config: Config, context: [String: Any]) async -> Outcome {
        let start = Date()
        guard let url = url(config) else { return .builtin }
        let label = url.lastPathComponent
        let outcome: Outcome = if let source = try? String(contentsOf: url, encoding: .utf8) {
            run(source: source, name: url.lastPathComponent, context: context)
        } else {
            .failed("cannot read \(url.lastPathComponent)")
        }
        logOutcome(outcome, name: label, seconds: Date().timeIntervalSince(start))
        return outcome
    }

    /// Scripts that display stopped waiting for and that still run, by path
    static let stragglers = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    /// For display (xq status, the menu bar, the MCP tool status): the script's answer, or nil when it gives none
    /// within limit. JavaScript cannot be stopped from outside, so the script then goes on alone, and while it does
    /// it is not asked again (nil at once): a script that never returns costs one thread, not one per status.
    /// The checks that start a job (Turn.step, Lending.look) call decide(config:context:) and wait for the answer.
    /// ask: what runs the script (Probes.policy)
    public static func decide(config: Config, context: [String: Any], within limit: Duration?,
                              ask: @escaping @Sendable (Config, [String: Any]) async -> Outcome = { await decide(config: $0, context: $1) }) async -> Outcome? {
        guard let limit, let key = url(config)?.path else { return await ask(config, context) }
        if stragglers.withLock({ $0[key, default: 0] > 0 }) { return nil }
        // Only handed to the script's task, and not used here again
        nonisolated(unsafe) let context = context
        // Both are read and written under the lock of stragglers
        final class Run: @unchecked Sendable {
            var ended = false
            var left = false
        }
        let run = Run()
        let answer = await TimeLimit.leaving(limit) { await ask(config, context) } ended: {
            stragglers.withLock { s in
                run.ended = true
                if run.left { s[key, default: 1] -= 1 }
            }
        }
        if answer == nil {
            stragglers.withLock { s in
                guard !run.ended else { return }
                run.left = true
                s[key, default: 0] += 1
            }
        }
        return answer
    }

    /// The last failure. Policies run every few seconds, so a failure is logged as an error only when it changes
    private static let lastFailure = OSAllocatedUnfairLock<String?>(initialState: nil)

    static func logOutcome(_ outcome: Outcome, name: String, seconds: Double) {
        let ms = Int(seconds * 1000)
        let failure: String? = if case .failed(let why) = outcome { why } else { nil }
        let before = lastFailure.withLock { last in
            defer { last = failure }
            return last
        }
        switch outcome {
        case .failed(let why) where why != before:
            Log.policy.error("policy failed: \(why, privacy: .public) (using the built-in rule)")
        case .failed(let why):
            Log.policy.debug("policy still fails: \(why, privacy: .public)")
        case .decided(let d):
            if before != nil { Log.policy.notice("\(name, privacy: .public) works again") }
            Log.policy.debug("\(name, privacy: .public): allow \(d.allow, privacy: .public), \(d.reason, privacy: .public) (\(ms, privacy: .public) ms)")
        case .builtin:
            if before != nil { Log.policy.notice("\(name, privacy: .public) works again") }
            Log.policy.debug("\(name, privacy: .public) returned nothing, so the built-in rule decides (\(ms, privacy: .public) ms)")
        }
    }

    /// Calls decide(ctx). It returns {allow, reason}, true / false, or undefined (use the built-in rule)
    public static func run(source: String, name: String, context: [String: Any]) -> Outcome {
        guard let js = JSContext() else { return .failed("cannot run JavaScript") }
        nonisolated(unsafe) var thrown: String?
        js.exceptionHandler = { _, e in thrown = e?.toString() ?? "error" }
        guard JSONSerialization.isValidJSONObject(context), let data = try? JSONSerialization.data(withJSONObject: context),
              let json = String(data: data, encoding: .utf8) else { return .failed("cannot build ctx") }
        js.evaluateScript(source)
        if let t = thrown { return .failed("\(name): \(t)") }
        guard let decide = js.objectForKeyedSubscript("decide"), decide.isObject else { return .failed("\(name) has no decide(ctx)") }
        let ctx = js.objectForKeyedSubscript("JSON").invokeMethod("parse", withArguments: [json]) as Any
        let r = decide.call(withArguments: [ctx])
        if let t = thrown { return .failed("\(name): \(t)") }
        guard let r, !r.isUndefined, !r.isNull else { return .builtin }
        let said = { (allow: Bool, reason: String) in
            Decision(allow: allow, reason: reason.isEmpty && !allow ? "\(name) decided to wait" : reason)
        }
        if r.isBoolean { return .decided(said(r.toBool(), "")) }
        guard r.isObject, let a = r.objectForKeyedSubscript("allow"), a.isBoolean else {
            return .failed("\(name): decide must return {allow: true or false, reason: \"text\"}")
        }
        let reason = r.objectForKeyedSubscript("reason").flatMap { $0.isString ? $0.toString() : nil } ?? ""
        return .decided(said(a.toBool(), reason))
    }

    /// The raw contents of config.json (so scripts can read keys you added yourself)
    public static func rawConfig() -> [String: Any] { Store.rawConfig() }

    /// The ctx passed to the script. A nil job means "the next ordinary job to come"
    public static func context(job: Job?, state s: State, procs: ProcTable, config c: Config, resources r: Resources,
                               builtin: Scheduler.Blocker?, now: Date = Date()) -> [String: Any] {
        let e = Planner.estimate(for: job, history: s.history, config: c, resources: r)
        let foreign = procs.foreign(watch: c.watch, managedRoots: Scheduler.managedRoots(s), waiters: Scheduler.waiters(s))
        let roots = procs.roots(of: foreign)
        let running: [[String: Any]] = s.running.map { j in
            ["id": j.id, "label": j.label, "project": j.project, "sims": j.sims,
             "seconds": j.started.map { now.timeIntervalSince($0) } ?? 0]
        }
        let youngest = (s.running.compactMap { $0.started.map { now.timeIntervalSince($0) } } + roots.map { Double($0.elapsed) }).min()
        let cap = Planner.capacity(config: c, resources: r, history: s.history)
        let nul = NSNull()
        return [
            "machine": [
                "cores": r.cores, "load1": r.load1, "busyCores": r.busyCores.map { $0 as Any } ?? nul,
                "availableGB": r.availableGB, "totalGB": r.totalGB, "thermal": r.thermal, "memoryPressure": r.memoryPressure,
            ].merging(cpuMinute(r), uniquingKeysWith: { a, _ in a }) as [String: Any],
            "usage": [
                "buildCores": Scheduler.buildCores(state: s, procs: procs, foreignRoots: roots),
                "ownCores": Scheduler.ownCores(state: s, procs: procs),
            ],
            "job": job.map { j -> Any in
                ["id": j.id, "kind": "job", "label": j.label, "project": j.project, "sims": j.sims,
                 "cores": j.userCores.map { $0 as Any } ?? nul, "gb": j.userGB.map { $0 as Any } ?? nul] as [String: Any]
            } ?? nul,
            "estimate": ["cores": e.cores, "gb": e.gb, "source": e.source],
            "reserveGB": Planner.reserve(c, r).gb,
            "running": running,
            "foreign": roots.map { ["pid": Int($0.pid), "name": $0.displayName, "seconds": $0.elapsed] as [String: Any] },
            "occupied": s.running.count + roots.count,
            "slots": max(1, c.slots),
            "youngestSeconds": youngest.map { $0 as Any } ?? nul,
            "builtin": ["allow": builtin == nil, "reason": builtin?.text ?? "", "maxSlots": cap.slots, "maxSlotsWhy": cap.why] as [String: Any],
            "config": rawConfig(),
        ]
    }

    /// The last minute of CPU samples and the efficiency cores (ctx.machine, and the MCP tool status). null where not
    /// known: busyCoresAvg and busyCoresPeak when the CPU was not sampled, the efficiency values on a Mac with one kind
    /// of core
    public static func cpuMinute(_ r: Resources) -> [String: Any] {
        let nul = NSNull()
        let m = r.minute
        return [
            "busyCoresAvg": m.map { $0.avg as Any } ?? nul,
            "busyCoresPeak": m.map { $0.peak as Any } ?? nul,
            "cpuSamples": m?.samples ?? 0,
            "cpuSeconds": m?.seconds ?? 0,
            "cpuNearFull": r.cpuNearFull,
            "efficiencyCores": r.efficiencyCores.map { $0 as Any } ?? nul,
            "busyEfficiencyCores": r.busyEfficiency.map { $0 as Any } ?? nul,
            "busyEfficiencyAvg": m?.efficiencyAvg.map { $0 as Any } ?? nul,
            "efficiencyFull": r.efficiencyFull,
        ]
    }

    /// The ctx passed to the script about booting a simulator for wait w (xq sim take, the MCP tool sim_take): job
    /// is the wait, with kind "simulator", and estimate is a simulator's (Planner.boot)
    public static func context(boot w: SimWait, state s: State, procs: ProcTable, config c: Config, resources r: Resources,
                               builtin: Scheduler.Blocker?, now: Date = Date()) -> [String: Any] {
        var ctx = context(job: nil, state: s, procs: procs, config: c, resources: r, builtin: builtin, now: now)
        let e = Planner.boot
        ctx["job"] = ["id": w.id, "kind": "simulator", "label": w.label, "simulator": w.name, "sims": [w.udid],
                      "cores": e.cores, "gb": e.gb] as [String: Any]
        ctx["estimate"] = ["cores": e.cores, "gb": e.gb, "source": e.source] as [String: Any]
        return ctx
    }
}
