import Foundation

/// What the last minute of CPU samples says (CPUHistory.minute). A single 0.5 s sample swings a lot on a busy Mac, so
/// xq status, explain and ctx.machine show this next to it. It is for people, agents and policy scripts to read: the
/// built-in rules still decide by the sample taken just now (busyCores)
public struct CPUMinute: Codable, Equatable, Sendable {
    /// Samples in the window, the one taken just now included (1: no others from the last minute)
    public var samples: Int
    /// How far back the samples reach, in seconds (at most CPUHistory.window)
    public var seconds: Double
    /// Cores in use on average, weighted by how long each sample measured
    public var avg: Double
    /// Cores in use in the busiest sample
    public var peak: Double
    /// Efficiency cores in use on average (nil when no sample measured them apart)
    public var efficiencyAvg: Double?

    public init(samples: Int, seconds: Double, avg: Double, peak: Double, efficiencyAvg: Double? = nil) {
        self.samples = samples
        self.seconds = seconds
        self.avg = avg
        self.peak = peak
        self.efficiencyAvg = efficiencyAvg
    }

    /// "Near full": the average is at least this share of the cores
    public static let nearFull = 0.9
    /// The samples must reach back this far before xq says what the last minute was like
    public static let enough: Double = 40

    /// The samples reach back far enough to speak for the last minute
    public var covers: Bool { samples >= 2 && seconds >= Self.enough }
}

/// The last minute of CPU samples, shared by every xq process on the Mac: cpu-samples.json in the state folder
/// (XQ_HOME moves it with the rest).
///
/// Who adds samples: every xq that samples the CPU (Resources.sampled): xq status, the MCP tools status and explain,
/// xq policy check, and each waiting xq run and simulator wait at each of its checks (every 2 s). The menu bar app adds
/// one at each refresh, also while its menu is closed (every 10 s while something runs or waits, every 30 s when
/// idle), from the CPU time used since its last refresh. So while anything runs or waits, there are samples. When
/// nothing does and the menu bar app is not running, there may be none: then the sample taken just now is shown alone,
/// and the text says so.
///
/// Several processes write it at once. A write replaces the file in one step, so a reader never sees half of one;
/// writers take turns (cpu-samples.lock, never waited for: a sample that finds it taken is not kept, and others come
/// soon). The file keeps the last two minutes, a few kilobytes. A missing, unreadable or old file is the same as no
/// samples
public enum CPUHistory {
    public struct Sample: Codable, Equatable, Sendable {
        /// When the measurement ended
        public var at: Date
        /// How long it measured, in seconds
        public var seconds: Double
        /// Cores in use
        public var busy: Double
        /// Efficiency cores in use (nil on a Mac with one kind of core)
        public var efficiency: Double?

        public init(at: Date, seconds: Double, busy: Double, efficiency: Double? = nil) {
            self.at = at
            self.seconds = seconds
            self.busy = busy
            self.efficiency = efficiency
        }
    }

    struct File: Codable {
        var samples: [Sample]
    }

    /// The window the figures speak for
    public static let window: TimeInterval = 60
    /// What the file keeps
    static let kept: TimeInterval = 120
    static let most = 300
    /// A sample this close to the newest one kept is not written (many waiting jobs sample every 2 s)
    static let spacing: TimeInterval = 1

    static var url: URL { Store.directory.appendingPathComponent("cpu-samples.json") }
    static var lockURL: URL { Store.directory.appendingPathComponent("cpu-samples.lock") }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .millisecondsSince1970
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }()

    /// The kept samples, oldest first ([] when there is no file, or it cannot be read)
    public static func read() -> [Sample] {
        guard let data = try? Data(contentsOf: url), let file = try? decoder.decode(File.self, from: data) else { return [] }
        return file.samples
    }

    /// The sample in r, if the CPU was sampled
    static func sample(of r: Resources, at: Date, seconds: Double = 0.5) -> Sample? {
        r.busyCores.map { Sample(at: at, seconds: seconds, busy: $0, efficiency: r.busyEfficiency) }
    }

    /// Records the sample in r (if it has one) and fills r.minute from it and the others kept
    public static func keep(_ r: Resources, now: Date = Date()) -> Resources {
        guard let sample = sample(of: r, at: now) else { return r }
        let others = read()
        record(sample)
        var r = r
        r.minute = minute(others, now: now, current: sample)
        return r
    }

    /// Adds a sample to the file, dropping the ones older than two minutes. Returns whether it was written: not when
    /// another process is writing, nor when the newest sample kept is less than a second older
    @discardableResult
    public static func record(_ sample: Sample) -> Bool {
        guard (try? Store.ensureDirectory()) != nil else { return false }
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        defer { flock(fd, LOCK_UN) }
        // Read again under the lock: another process may have written since
        var samples = read()
        if let newest = samples.last, abs(sample.at.timeIntervalSince(newest.at)) < spacing, sample.seconds <= newest.seconds {
            return false
        }
        samples.append(sample)
        // Two minutes either way: a sample far in the future is from before the clock was set back
        samples = samples.filter { abs(sample.at.timeIntervalSince($0.at)) < kept }
            .sorted { $0.at < $1.at }
        samples = Array(samples.suffix(most))
        guard let data = try? encoder.encode(File(samples: samples)) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// What the samples of the last minute say, current (the one taken just now) included. Samples from the future
    /// (the clock was set back) are left out. nil when there is none at all
    public static func minute(_ samples: [Sample], now: Date, current: Sample? = nil) -> CPUMinute? {
        var inWindow = samples.filter { now.timeIntervalSince($0.at) < window && $0.at <= now.addingTimeInterval(1) }
        if let current, !inWindow.contains(current) { inWindow.append(current) }
        guard !inWindow.isEmpty else { return nil }
        // A sample counts for as long as it measured (at least a tenth of a second)
        let weight = { (s: Sample) in max(0.1, s.seconds) }
        let total = inWindow.reduce(0) { $0 + weight($1) }
        let avg = inWindow.reduce(0) { $0 + $1.busy * weight($1) } / total
        let measured = inWindow.filter { $0.efficiency != nil }
        let eTotal = measured.reduce(0) { $0 + weight($1) }
        let eAvg = measured.isEmpty ? nil : measured.reduce(0) { $0 + ($1.efficiency ?? 0) * weight($1) } / eTotal
        let start = inWindow.map { $0.at.addingTimeInterval(-$0.seconds) }.min() ?? now
        return CPUMinute(samples: inWindow.count, seconds: min(window, max(0, now.timeIntervalSince(start))),
                         avg: avg, peak: inWindow.map(\.busy).max() ?? avg, efficiencyAvg: eAvg)
    }

    /// The CPU time read at one moment, to make a sample from the time used until the next reading (the menu bar app,
    /// which refreshes every 10 to 30 s while its menu is closed, and does not wait half a second for a sample then)
    public struct Reading: Sendable {
        public var ticks: Resources.Ticks
        public var at: Date

        public init(ticks: Resources.Ticks, at: Date) {
            self.ticks = ticks
            self.at = at
        }

        public static func now() -> Reading? { Resources.Ticks.now().map { Reading(ticks: $0, at: Date()) } }

        /// The sample from previous to this reading: none when there is no previous one, or it is too old to speak for
        /// the last minute (or newer than this one)
        public func sample(since previous: Reading?, resources: Resources) -> Sample? {
            guard let previous else { return nil }
            let seconds = at.timeIntervalSince(previous.at)
            guard seconds >= 0.2, seconds <= CPUHistory.window else { return nil }
            var r = resources
            r.busyCores = nil
            r.busyEfficiency = nil
            r.apply(ticks.since(previous.ticks))
            return CPUHistory.sample(of: r, at: at, seconds: seconds)
        }
    }

    /// Reads the CPU time now and records the sample since previous (the menu bar app). Returns this reading, for next time
    public static func note(since previous: Reading?) -> Reading? {
        guard let reading = Reading.now() else { return previous }
        if let s = reading.sample(since: previous, resources: Resources.current()) { record(s) }
        return reading
    }
}

#if DEBUG
/// For tests and demos, in debug builds only: XQ_FAKE_CPU gives the CPU sample instead of measuring it, as
/// "<cores in use>" or "<cores in use>,<efficiency cores in use>/<efficiency cores>" (for example "6.6,2/2")
enum FakeCPU {
    static func resources(env: [String: String] = ProcessInfo.processInfo.environment) -> Resources? {
        guard let spec = env["XQ_FAKE_CPU"], !spec.isEmpty else { return nil }
        let parts = spec.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let busy = Double(parts[0]) else { return nil }
        var r = Resources.current()
        r.busyCores = busy
        r.busyEfficiency = nil
        if parts.count > 1 {
            let e = parts[1].split(separator: "/")
            if e.count == 2, let used = Double(e[0]), let count = Int(e[1]) {
                r.efficiencyCores = count
                r.busyEfficiency = used
            }
        } else if r.efficiencyCores != nil {
            r.efficiencyCores = nil
        }
        return r
    }
}
#endif
