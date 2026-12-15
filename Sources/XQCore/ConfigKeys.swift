import Foundation

/// The config keys as people see them (the menu bar's Settings window): each key's group, default and meaning, and its
/// value in the config in use. docs/configuration.md says the same at length; a test keeps the two in step
public enum ConfigKeys {
    public struct Key: Sendable, Equatable {
        public let name: String
        public let group: String
        /// The default as people read it: a value, or what xq does without one ("automatic", "no limit")
        public let defaultText: String
        public let meaning: String
    }

    /// One key with its value in the config in use
    public struct Row: Sendable, Equatable, Identifiable {
        public let key: Key
        /// The value in use, as JSON ("true", "3", "\"cores\"", "[\"xcodebuild\"]"), or the default text when none is set
        public let value: String
        /// The value in use differs from the default
        public let changed: Bool
        /// No value is set, and xq decides (value is the default text: "automatic", "learned", "no limit")
        public var automatic: Bool { value == key.defaultText && !changed && !ConfigKeys.isJSON(value) }
        public var id: String { key.name }
    }

    public static let groups = ["Queue", "Size of a job", "Built-in policies", "Simulators"]

    public static let all: [Key] = [
        Key(name: "slots", group: "Queue", defaultText: "1",
            meaning: "Jobs that may always run at once. A watched program outside xq counts as one"),
        Key(name: "maxSlots", group: "Queue", defaultText: "automatic",
            meaning: "Upper limit on jobs at once (for the built-in policies)"),
        Key(name: "policy", group: "Queue", defaultText: "\"cores\"",
            meaning: "Decides whether one more job fits beyond slots, and whether a simulator may be booted for a loan: "
                + "cores, sims, agent, or a policy script"),
        Key(name: "policyOptions", group: "Queue", defaultText: "none",
            meaning: "Free-form options for policy scripts (ctx.config.policyOptions), and autoAdmit: rules that admit "
                + "a job, a turn or a simulator boot by themselves under the agent policy"),
        Key(name: "agentTimeoutSeconds", group: "Queue", defaultText: "0",
            meaning: "With the agent policy: after this many seconds without an admit or a hold, the cores rule decides. "
                + "0 waits for an agent forever"),
        Key(name: "exclusiveDerivedData", group: "Queue", defaultText: "true",
            meaning: "true: a DerivedData folder is used by one job at a time. false: test jobs may share it with each other"),
        Key(name: "nice", group: "Queue", defaultText: "10",
            meaning: "nice value for commands (0 for none)"),
        Key(name: "watch", group: "Queue", defaultText: "[\"xcodebuild\"]",
            meaning: "Process or script names that count as busy when they run outside xq"),
        Key(name: "jobCores", group: "Size of a job", defaultText: "learned",
            meaning: "CPU cores one job uses"),
        Key(name: "jobGB", group: "Size of a job", defaultText: "learned",
            meaning: "Memory one job uses, including its simulator (GB)"),
        Key(name: "reserveGB", group: "Size of a job", defaultText: "10% of memory, at least 4",
            meaning: "Memory to leave free for everything else (GB)"),
        Key(name: "maxThermal", group: "Built-in policies", defaultText: "1",
            meaning: "Add a job only while the thermal state is at most this (0 nominal, 1 fair, 2 serious)"),
        Key(name: "rampSeconds", group: "Built-in policies", defaultText: "90",
            meaning: "Add a job only this many seconds after the last one started, so its start-up load is visible first"),
        Key(name: "cpuScope", group: "Built-in policies", defaultText: "\"builds\"",
            meaning: "How free CPU is measured. builds: only builds and simulators. machine: the whole Mac"),
        Key(name: "coreLimit", group: "Built-in policies", defaultText: "core count",
            meaning: "Cores that may be busy. Above the core count, it packs more in"),
        Key(name: "squeeze", group: "Built-in policies", defaultText: "false",
            meaning: "Add a job if any CPU is free at all, even less than one job's estimate"),
        Key(name: "discountOwnJobs", group: "Built-in policies", defaultText: "false",
            meaning: "With cpuScope machine, subtract the cores used by xq's own jobs"),
        Key(name: "leaseMinutes", group: "Simulators", defaultText: "60",
            meaning: "Length of a loan (xq sim take, sim_take) and the time limit of a turn (xq take, take), in minutes"),
        Key(name: "idleShutdownMinutes", group: "Simulators", defaultText: "3",
            meaning: "Shut down a simulator after it has been unused this long (0 to never)"),
        Key(name: "idleShutdownIgnoresIdb", group: "Simulators", defaultText: "true",
            meaning: "true: an idb_companion never keeps a simulator booted"),
        Key(name: "idleShutdownWhileWaiting", group: "Simulators", defaultText: "true",
            meaning: "true: a simulator that only waiting jobs hold counts down too; the job boots it again when it starts"),
        Key(name: "neverUse", group: "Simulators", defaultText: "[]",
            meaning: "UDIDs that are never lent out"),
        Key(name: "keepBooted", group: "Simulators", defaultText: "[]",
            meaning: "UDIDs that are never shut down, not even by xq sim tidy"),
        Key(name: "maxBootedSimulators", group: "Simulators", defaultText: "no limit",
            meaning: "The most simulators booted at once. Beyond it, booting one for a loan waits"),
    ]

    /// Keys that Config does not hold as they are written: their value comes from the config file as JSON
    static let rawKeys: Set<String> = ["policyOptions"]

    /// Every key with its value in config (the config in use). raw: the config as JSON (Store.rawConfig), for the keys
    /// Config does not hold as written (policyOptions)
    public static func rows(_ config: Config, raw: [String: Any] = [:]) -> [Row] {
        let used = json(config), defaults = json(Config())
        return all.map { k in
            let value = rawKeys.contains(k.name) ? raw[k.name].map(text) : used[k.name].map(text)
            return Row(key: k, value: value ?? k.defaultText, changed: value != defaults[k.name].map(text))
        }
    }

    /// Keys in the config files that xq does not know (a typo, or a key of another version), with their values
    public static func unknown(_ raw: [String: Any]) -> [(name: String, value: String)] {
        let known = Set(all.map(\.name))
        return raw.keys.filter { !known.contains($0) }.sorted().map { ($0, text(raw[$0] as Any)) }
    }

    /// Whether text reads as a JSON value ("3", "true", "\"cores\"", "[]") rather than words
    public static func isJSON(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil
    }

    /// The config as a JSON object (keys without a value are left out)
    static func json(_ config: Config) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(config),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    /// One value as JSON on one line, with a space after each comma between items (so that it wraps between them)
    static func text(_ value: Any) -> String {
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
        if let a = value as? [Any] { return "[" + a.map(text).joined(separator: ", ") + "]" }
        if let d = value as? [String: Any] {
            return "{" + d.keys.sorted().map { "\(text($0)): \(text(d[$0] as Any))" }.joined(separator: ", ") + "}"
        }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return "\(value)"
        }
        // Written as a one-element array (a bare scalar is not valid JSON for every option), then unwrapped
        let s = String(decoding: data, as: UTF8.self)
        return String(s.dropFirst().dropLast())
    }
}
