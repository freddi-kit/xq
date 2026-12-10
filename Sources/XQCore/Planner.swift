import Foundation

/// Estimate for one job
public struct Estimate: Equatable, Sendable {
    public var cores: Double
    public var gb: Double
    /// Where it came from (given, 3 records of the same job, machine size, etc.)
    public var source: String
    /// What it is an estimate of, as messages say it: "job", or "simulator" for booting one (Planner.boot)
    public var per = "job"

    public init(cores: Double, gb: Double, source: String, per: String = "job") {
        self.cores = cores
        self.gb = gb
        self.source = source
        self.per = per
    }

    public var text: String { String(format: "%.1f cores, %.1f GB per %@ (%@)", cores, gb, per, source) }
}

/// Decides how many jobs run at once.
/// Values from settings (config.json) or xq run --cores / --mem take precedence. Otherwise automatic:
/// xq computes them from the machine size and the CPU and memory measured on past jobs
public enum Planner {
    /// Number of records used (newest first)
    static let recent = 10
    /// With fewer records than this, blend with the machine-size estimate (so one record cannot swing it much)
    static let trusted = 3

    /// Estimate when there are no records (from machine size: half the cores, one eighth of the memory)
    public static func fallback(_ r: Resources) -> Estimate {
        Estimate(cores: max(1, Double(r.cores) / 2), gb: max(1, r.totalGB / 8), source: "no records: from machine size")
    }

    /// Estimate for booting a simulator for a loan (xq sim take, the MCP tool sim_take): its start-up load, and the
    /// memory it keeps once booted
    public static let boot = Estimate(cores: 1, gb: 2, source: "booting it for a loan", per: "simulator")

    /// From past records (same label, then same project, then all)
    public static func learned(label: String?, project: String?, history: [Done], resources r: Resources) -> Estimate {
        let measured = history.filter { $0.avgCores != nil && $0.peakGB != nil }
        let groups: [(String, [Done])] = [
            ("same job", label.map { l in measured.filter { $0.label == l } } ?? []),
            ("same project", project.map { p in measured.filter { $0.project == p } } ?? []),
            ("past jobs", measured),
        ]
        guard let (name, hits) = groups.first(where: { !$0.1.isEmpty }) else { return fallback(r) }
        let last = hits.suffix(recent)
        var cores = last.compactMap(\.avgCores).reduce(0, +) / Double(last.count)
        var gb = last.compactMap(\.peakGB).reduce(0, +) / Double(last.count)
        var source = "\(last.count) \(last.count == 1 ? "record" : "records") of \(name)"
        if last.count < trusted {
            let f = fallback(r), w = Double(last.count) / Double(trusted)
            cores = cores * w + f.cores * (1 - w)
            gb = gb * w + f.gb * (1 - w)
            source += " (blended with machine size until \(trusted) records)"
        }
        return Estimate(cores: min(Double(r.cores), max(0.5, cores)), gb: min(r.totalGB, max(0.5, gb)), source: source)
    }

    /// Estimate for this job (xq run options, then settings, then automatic)
    public static func estimate(for job: Job?, history: [Done], config c: Config, resources r: Resources) -> Estimate {
        var e = learned(label: job?.label, project: job?.project, history: history, resources: r)
        var given: [String] = []
        if let v = job?.userCores { e.cores = v; given.append("cores from xq run") } else if let v = c.jobCores { e.cores = v; given.append("cores from config") }
        if let v = job?.userGB { e.gb = v; given.append("memory from xq run") } else if let v = c.jobGB { e.gb = v; given.append("memory from config") }
        if !given.isEmpty { e.source = given.count == 2 ? given.joined(separator: ", ") : given[0] + ", rest from " + e.source }
        return e
    }

    /// Memory kept free for other work (settings, otherwise automatic: 10% of the total, at least 4 GB)
    public static func reserve(_ c: Config, _ r: Resources) -> (gb: Double, given: Bool) {
        if let v = c.reserveGB { return (v, true) }
        return (max(4, r.totalGB * 0.1), false)
    }

    /// Maximum jobs at once (settings, otherwise automatic: the smaller of cores ÷ cores per job and (memory − reserve) ÷ memory per job). Never below slots
    public static func capacity(config c: Config, resources r: Resources, history: [Done]) -> (slots: Int, why: String) {
        let cap = max(1, c.slots)
        if let m = c.maxSlots { return (max(cap, m), "config") }
        let e = estimate(for: nil, history: history, config: c, resources: r)
        let keep = reserve(c, r).gb
        let byMemory = Int(max(0, r.totalGB - keep) / max(0.25, e.gb))
        if bySims(c) {
            return (max(cap, byMemory), String(format: "automatic (by sims): (%.0f − reserve %.1f) GB ÷ %.1f GB per job. %@", r.totalGB, keep, e.gb, e.source))
        }
        let limit = coreLimit(c, r)
        let byCPU = Int(limit / max(0.25, e.cores))
        let n = max(cap, min(byCPU, byMemory))
        let cpu = c.coreLimit == nil ? "\(r.cores) cores" : String(format: "allowed %g cores", limit)
        return (n, String(format: "automatic: %@ ÷ %.1f, (%.0f − reserve %.1f) GB ÷ %.1f. %@", cpu, e.cores, r.totalGB, keep, e.gb, e.source))
    }

    /// How much CPU load is allowed (coreLimit from settings, otherwise the core count)
    public static func coreLimit(_ c: Config, _ r: Resources) -> Double { c.coreLimit ?? Double(r.cores) }

    /// Whether to limit by simulator count (the sims policy)
    public static func bySims(_ c: Config) -> Bool { Policy.name(c) == "sims" }

    /// Whether to count only builds and simulators (cpuScope)
    public static func buildsOnly(_ c: Config) -> Bool { c.cpuScope != "machine" }

    /// Free cores: allowed cores − cores in use.
    /// builds (default): only cores used by builds and simulators (buildCores).
    /// machine: the whole machine (measured, otherwise the 1-minute load average). With discountOwnJobs, jobs inside xq are subtracted
    public static func freeCores(config c: Config, resources r: Resources, ownCores: Double = 0, buildCores: Double = 0) -> Double {
        if buildsOnly(c) { return coreLimit(c, r) - buildCores }
        let busy = max(0, r.busy - (c.discountOwnJobs ? ownCores : 0))
        return coreLimit(c, r) - busy
    }

    /// Why one more job cannot be admitted (nil means it can): does this job's estimate fit in the CPU and memory free right now?
    /// With squeeze, any free CPU at all is enough. ownCores: cores used by jobs running inside xq
    public static func shortage(_ e: Estimate, config c: Config, resources r: Resources, ownCores: Double = 0,
                                buildCores: Double = 0) -> String? {
        if r.thermal > c.maxThermal { return "machine is \(Resources.thermalWord(r.thermal))" }
        if bySims(c) {
            if r.memoryPressure >= 2 { return "memory pressure is \(Resources.pressureWord(r.memoryPressure))" }
            return memoryShortage(e, config: c, resources: r)
        }
        let free = freeCores(config: c, resources: r, ownCores: ownCores, buildCores: buildCores)
        let own = buildsOnly(c) ? String(format: ", builds and simulators use %.1f cores", buildCores)
            : c.discountOwnJobs && ownCores > 0 ? String(format: ", %.1f cores of xq jobs subtracted", ownCores) : ""
        if c.squeeze {
            if free <= 0 { return String(format: "no free CPU (%.1f cores free%@)", max(0, free), own) }
        } else if free < e.cores {
            return String(format: "not enough free CPU (%.1f cores free%@ < %@)", max(0, free), own, e.text)
        }
        return memoryShortage(e, config: c, resources: r)
    }

    /// Why this job's estimate does not fit in memory (after the reserve)
    static func memoryShortage(_ e: Estimate, config c: Config, resources r: Resources) -> String? {
        let keep = reserve(c, r).gb
        if r.availableGB - e.gb < keep {
            return String(format: "not enough free memory (%.1f GB free − %.1f GB per %@ < reserve %.1f GB)", r.availableGB, e.gb, e.per, keep)
        }
        return nil
    }
}
