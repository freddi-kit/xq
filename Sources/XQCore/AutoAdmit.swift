import Foundation

/// Rules that admit by themselves under the agent policy, written by a person or an agent in the config:
/// `policyOptions.autoAdmit`, so a project's .xq/config.json may carry them too.
///
/// xq does not decide here. There are no built-in rules and no defaults: without rules nothing is admitted by
/// itself, and a job, turn or simulator boot that no rule matches waits for an admit as before. A rule only reads
/// what xq already measures (free memory, memory pressure, thermal state, what runs, when the last one started), and a
/// condition left out is not checked. A rule that cannot be read (an unknown key, a value of the wrong kind) never
/// matches, so a typo can only make xq admit less, and explain says what is wrong with it.
///
/// The rules apply only where the agent policy waits for an admit: beyond `slots`, before agentTimeoutSeconds. An
/// admit by a rule is recorded as any admit is (Job.Decision, by "rule: <name>")
public enum AutoAdmit {
    /// The keys a rule may have
    public static let keys = ["name", "label", "project", "kind", "minAvailableGB", "maxMemoryPressure", "maxThermal",
                              "maxRunning", "minSecondsSinceStart"]

    /// What a rule applies to: a job (xq run), a turn (xq take, the MCP tool take) or the boot of a simulator for a
    /// loan (xq sim take, the MCP tool sim_take), as wait_for_admit names them
    public static let kinds = ["job", "turn", "boot"]

    /// memoryPressure values as Resources keeps them (1 normal, 2 warning, 4 critical)
    static let pressures: [(name: String, level: Int)] = [("normal", 1), ("warning", 2), ("critical", 4)]

    /// Thermal states (0 to 3): Apple's names, and the words xq status uses for them
    static let thermals: [(names: [String], level: Int)] = [
        (["nominal", "normal"], 0), (["fair", "warm"], 1), (["serious", "hot"], 2), (["critical", "very hot"], 3),
    ]

    /// One rule, as written. A condition that is nil is not checked
    public struct Rule: Equatable, Sendable {
        /// Its place in the list, from 1
        public var position: Int
        /// Shown in the admit ("admitted (rule: <name>)"); the label, or "rule <position>", when left out
        public var name: String?
        /// The label starts with this
        public var label: String?
        /// The project (the folder the job or turn was started in) is this. A simulator boot has no project
        public var project: String?
        /// Applies only to these kinds (job, turn, boot)
        public var kinds: [String]?
        /// At least this much memory is available (GB)
        public var minAvailableGB: Double?
        /// Memory pressure at most this (1 normal, 2 warning, 4 critical)
        public var maxMemoryPressure: Int?
        /// Thermal state at most this (0 nominal, 1 fair, 2 serious, 3 critical)
        public var maxThermal: Int?
        /// Fewer than this many run now (jobs and turns in xq, and watched programs outside it, as slots count them),
        /// so that at most this many run once it starts
        public var maxRunning: Int?
        /// The last job or turn started (or simulator was lent to boot) at least this many seconds ago
        public var minSecondsSinceStart: Double?
        /// What is wrong with it: a rule with problems never matches
        public var problems: [String] = []

        public init(position: Int, name: String? = nil, label: String? = nil, project: String? = nil,
                    kinds: [String]? = nil, minAvailableGB: Double? = nil, maxMemoryPressure: Int? = nil,
                    maxThermal: Int? = nil, maxRunning: Int? = nil, minSecondsSinceStart: Double? = nil,
                    problems: [String] = []) {
            self.position = position
            self.name = name
            self.label = label
            self.project = project
            self.kinds = kinds
            self.minAvailableGB = minAvailableGB
            self.maxMemoryPressure = maxMemoryPressure
            self.maxThermal = maxThermal
            self.maxRunning = maxRunning
            self.minSecondsSinceStart = minSecondsSinceStart
            self.problems = problems
        }

        /// How it is named in admits and in explain
        public var title: String { name ?? label ?? "rule \(position)" }

        /// Why it does not match these facts (empty: it matches)
        public func misses(_ f: Facts) -> [String] {
            if !problems.isEmpty { return problems }
            var out: [String] = []
            if let k = kinds, !k.contains(f.kind) { out.append("it is a \(f.kind), and the rule is for \(k.joined(separator: ", "))") }
            if let l = label, !f.label.hasPrefix(l) { out.append("the label does not start with \"\(l)\"") }
            if let p = project, f.project != p {
                out.append(f.project.map { "the project is \($0), not \(p)" } ?? "a simulator boot has no project")
            }
            if let gb = minAvailableGB, f.availableGB < gb {
                out.append(String(format: "%.1f GB free (at least %g needed)", f.availableGB, gb))
            }
            if let p = maxMemoryPressure, f.memoryPressure > p {
                out.append("memory pressure \(Resources.pressureWord(f.memoryPressure)) (at most \(Resources.pressureWord(p)))")
            }
            if let t = maxThermal, f.thermal > t {
                out.append("thermal \(Resources.thermalWord(f.thermal)) (at most \(Resources.thermalWord(t)))")
            }
            if let n = maxRunning, f.running >= n { out.append("\(f.running) running (fewer than \(n) needed)") }
            if let s = minSecondsSinceStart, let y = f.sinceStart, y < s {
                out.append("the last one started \(Format.duration(Int(y))) ago (at least \(Format.duration(Int(s.rounded(.up)))) needed)")
            }
            return out
        }

        /// The figures it checked, for the admit's reason: "12.3 GB free, memory pressure normal, 2 running"
        public func checked(_ f: Facts) -> String {
            var out: [String] = []
            if minAvailableGB != nil { out.append(String(format: "%.1f GB free", f.availableGB)) }
            if maxMemoryPressure != nil { out.append("memory pressure \(Resources.pressureWord(f.memoryPressure))") }
            if maxThermal != nil { out.append("thermal \(Resources.thermalWord(f.thermal))") }
            if maxRunning != nil { out.append("\(f.running) running") }
            if minSecondsSinceStart != nil {
                out.append(f.sinceStart.map { "the last one started \(Format.duration(Int($0))) ago" } ?? "nothing running")
            }
            return out.isEmpty ? "no conditions" : out.joined(separator: ", ")
        }
    }

    /// What the rules look at, for one job, turn or simulator boot
    public struct Facts: Equatable, Sendable {
        /// job, turn or boot
        public var kind: String
        public var label: String
        /// nil for a simulator boot
        public var project: String?
        public var availableGB: Double
        public var memoryPressure: Int
        public var thermal: Int
        /// Jobs and turns running in xq, and watched programs outside it (as slots count them)
        public var running: Int
        /// Seconds since the last job or turn started (or simulator was lent to boot, for a boot); nil when none
        public var sinceStart: Double?

        public init(kind: String, label: String, project: String?, availableGB: Double, memoryPressure: Int, thermal: Int,
                    running: Int, sinceStart: Double?) {
            self.kind = kind
            self.label = label
            self.project = project
            self.availableGB = availableGB
            self.memoryPressure = memoryPressure
            self.thermal = thermal
            self.running = running
            self.sinceStart = sinceStart
        }

        public init(kind: String, label: String, project: String?, resources r: Resources, running: Int, sinceStart: Double?) {
            self.init(kind: kind, label: label, project: project, availableGB: r.availableGB, memoryPressure: r.memoryPressure,
                      thermal: r.thermal, running: running, sinceStart: sinceStart)
        }
    }

    /// The first rule that matches, with the figures it checked
    public struct Match: Equatable, Sendable {
        public var rule: Rule
        public var reason: String

        /// The admit it records
        public func decision(at now: Date = Date()) -> Job.Decision {
            Job.Decision(kind: .admit, reason: reason, by: "rule: \(rule.title)", at: now)
        }
    }

    /// What the rules say about one item: the rule that matches (the first in the list), and why each rule before it
    /// did not
    public struct Verdict: Equatable, Sendable {
        public var match: Match?
        public var misses: [Miss]

        public struct Miss: Equatable, Sendable {
            public var rule: Rule
            public var why: [String]
        }

        /// For explain: "rule MyApp UI test matches (12.3 GB free, 2 running)", "no rule matches (MyApp UI test:
        /// 8.2 GB free (at least 10 needed); rule 2: unknown key memoryPresure ...)", "no rules in policyOptions.autoAdmit"
        public var text: String {
            if let m = match { return "rule \(m.rule.title) matches (\(m.reason))" }
            if misses.isEmpty { return "no rules in policyOptions.autoAdmit" }
            return "no rule matches ("
                + misses.map { "\($0.rule.title): \($0.why.joined(separator: ", "))" }.joined(separator: "; ") + ")"
        }

        public var json: [String: Any] {
            [
                "matched": match.map { $0.rule.title as Any } ?? NSNull(),
                "reason": match.map { $0.reason as Any } ?? NSNull(),
                "misses": misses.map { ["rule": $0.rule.title, "position": $0.rule.position, "why": $0.why] as [String: Any] },
            ]
        }
    }

    /// For explain when nothing waits: how many rules there are, and what is wrong with those that cannot be read
    public static func summary(_ rules: [Rule]) -> String {
        if rules.isEmpty { return "no rules in policyOptions.autoAdmit" }
        let bad = rules.filter { !$0.problems.isEmpty }
        return "\(rules.count) rule\(rules.count == 1 ? "" : "s") in policyOptions.autoAdmit"
            + (bad.isEmpty ? "" : " (" + bad.map { "\($0.title) never matches: \($0.problems.joined(separator: ", "))" }
                .joined(separator: "; ") + ")")
    }

    /// The rules, in order, against facts: the first one that matches wins
    public static func verdict(_ rules: [Rule], _ f: Facts) -> Verdict {
        var misses: [Verdict.Miss] = []
        for r in rules {
            let why = r.misses(f)
            if why.isEmpty { return Verdict(match: Match(rule: r, reason: r.checked(f)), misses: misses) }
            misses.append(.init(rule: r, why: why))
        }
        return Verdict(match: nil, misses: misses)
    }

    /// What the rules say about a waiting job (explain, xq policy check): the rule that matches, or why each one does
    /// not. They only stand in for an admit beyond slots, at the head of the queue
    public static func explain(_ job: Job, state: State, procs: ProcTable, config: Config, resources: Resources,
                               now: Date = Date()) -> (text: String, json: [String: Any]) {
        let rules = config.autoAdmit
        var json: [String: Any] = ["rules": rules.count]
        if let d = job.decision {
            return ("auto-admit: not asked (\(d.kind == .admit ? "already admitted" : "held"))", json)
        }
        let v = AutoAdmit.verdict(rules, Scheduler.autoAdmitFacts(for: job, state: state, procs: procs, config: config,
                                                                  resources: resources, now: now))
        json.merge(v.json) { _, new in new }
        let then = rules.isEmpty ? "" : v.match != nil ? ": it is admitted beyond slots once nothing else stops it"
            : ": beyond slots it waits for an admit"
        return ("auto-admit: " + v.text + then, json)
    }

    // MARK: Reading them from the config

    struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// Decodes anything, to step over a value of the wrong kind in a list
    struct Skip: Decodable { init(from decoder: Decoder) {} }

    /// policyOptions.autoAdmit of a config being decoded (Config.init(from:)). Never throws: what cannot be read
    /// becomes a rule with problems, which never matches
    static func rules(from decoder: Decoder) -> [Rule] {
        guard let top = try? decoder.container(keyedBy: Key.self), top.contains(Key("policyOptions")),
              let options = try? top.nestedContainer(keyedBy: Key.self, forKey: Key("policyOptions")),
              options.contains(Key("autoAdmit")) else { return [] }
        guard var list = try? options.nestedUnkeyedContainer(forKey: Key("autoAdmit")) else {
            return [Rule(position: 1, problems: ["policyOptions.autoAdmit is not a list of rules"])]
        }
        var out: [Rule] = []
        while !list.isAtEnd {
            let n = out.count + 1
            if var r = try? list.decode(Rule.self) {
                r.position = n
                out.append(r)
            } else {
                guard (try? list.decode(Skip.self)) != nil else { break }
                out.append(Rule(position: n, problems: ["it is not an object of conditions"]))
            }
        }
        return out
    }
}

extension AutoAdmit.Rule: Decodable {
    public init(from decoder: Decoder) throws {
        typealias Key = AutoAdmit.Key
        let c = try decoder.container(keyedBy: Key.self)
        self.init(position: 0)
        var problems: [String] = []
        for k in c.allKeys.map(\.stringValue).sorted() where !AutoAdmit.keys.contains(k) {
            problems.append("unknown key \(k) (a rule may have \(AutoAdmit.keys.joined(separator: ", ")))")
        }
        func text(_ k: String) -> String? {
            guard c.contains(Key(k)) else { return nil }
            if let s = try? c.decode(String.self, forKey: Key(k)), !s.isEmpty { return s }
            problems.append("\(k) must be text (not empty)")
            return nil
        }
        func number(_ k: String, atLeast low: Double) -> Double? {
            guard c.contains(Key(k)) else { return nil }
            if let d = try? c.decode(Double.self, forKey: Key(k)), d >= low { return d }
            problems.append("\(k) must be a number of at least \(Int(low))")
            return nil
        }
        name = text("name")
        label = text("label")
        project = text("project")
        if c.contains(Key("kind")) {
            let list = (try? c.decode([String].self, forKey: Key("kind"))) ?? (try? c.decode(String.self, forKey: Key("kind"))).map { [$0] }
            if let list, !list.isEmpty, list.allSatisfy(AutoAdmit.kinds.contains) {
                kinds = list
            } else {
                problems.append("kind must be \(AutoAdmit.kinds.joined(separator: ", ")), or a list of them")
            }
        }
        minAvailableGB = number("minAvailableGB", atLeast: 0)
        if c.contains(Key("maxMemoryPressure")) {
            let word = (try? c.decode(String.self, forKey: Key("maxMemoryPressure")))?.lowercased()
            if let level = AutoAdmit.pressures.first(where: { $0.name == word })?.level {
                maxMemoryPressure = level
            } else {
                problems.append("maxMemoryPressure must be normal, warning or critical")
            }
        }
        if c.contains(Key("maxThermal")) {
            let word = (try? c.decode(String.self, forKey: Key("maxThermal")))?.lowercased()
            if let word, let level = AutoAdmit.thermals.first(where: { $0.names.contains(word) })?.level {
                maxThermal = level
            } else if word == nil, let n = try? c.decode(Int.self, forKey: Key("maxThermal")), (0...3).contains(n) {
                maxThermal = n
            } else {
                problems.append("maxThermal must be nominal, fair, serious or critical (or 0 to 3)")
            }
        }
        if let n = number("maxRunning", atLeast: 1) {
            if n == n.rounded() { maxRunning = Int(n) } else { problems.append("maxRunning must be a whole number") }
        }
        minSecondsSinceStart = number("minSecondsSinceStart", atLeast: 0)
        self.problems = problems
    }
}

extension Job.Decision {
    /// An admit made by a rule in policyOptions.autoAdmit (AutoAdmit.Match.decision)
    public var byRule: Bool { kind == .admit && by.hasPrefix("rule: ") }
}
