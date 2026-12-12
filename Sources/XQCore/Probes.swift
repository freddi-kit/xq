import Foundation
import os

/// Time limits for work that may never end (Swift concurrency: a task group races the work against a sleep)
public enum TimeLimit {
    /// Runs body and returns its result, or nil when it has not ended within limit. body is then cancelled, which
    /// ends a command it runs (Shell.run: swift-subprocess kills the child), and given up to grace to finish, so that
    /// nothing is left behind. Never waits longer than limit + grace, even for work that ignores cancellation: that
    /// goes on alone, its result dropped. A nil limit means no limit
    public static func run<T: Sendable>(_ limit: Duration?, grace: Duration = .seconds(1),
                                        _ body: @escaping @Sendable () async -> T) async -> T? {
        await limited(limit, cancel: true, grace: grace, body)
    }

    /// The same for work that cannot be stopped (a JavaScript policy script): after limit the wait ends with nil and
    /// the work goes on alone, its result dropped. ended is called when the work ends, in time or not
    public static func leaving<T: Sendable>(_ limit: Duration?, _ body: @escaping @Sendable () async -> T,
                                            ended: @escaping @Sendable () -> Void = {}) async -> T? {
        await limited(limit, cancel: false, grace: .zero, body, ended: ended)
    }

    static func limited<T: Sendable>(_ limit: Duration?, cancel: Bool, grace: Duration, _ body: @escaping @Sendable () async -> T,
                                     ended: @escaping @Sendable () -> Void = {}) async -> T? {
        guard let limit else {
            let r = await body()
            ended()
            return r
        }
        let (results, result) = AsyncStream.makeStream(of: T.self)
        let (endings, end) = AsyncStream.makeStream(of: Void.self)
        // Not a child task: a task group would wait for it, however long it takes. It keeps the task-local values
        // (Store.home, Probes.current)
        let work = Task {
            let r = await body()
            ended()
            result.yield(r)
            result.finish()
            end.finish()
        }
        if let r = await within(limit, { for await r in results { return r }; return nil }) { return r }
        guard cancel else { return nil }
        work.cancel()
        _ = await within(grace) { for await _ in endings {}; return true }
        return nil
    }

    /// What op returns, or nil if it has not returned within limit (op is then cancelled and must end)
    static func within<T: Sendable>(_ limit: Duration, _ op: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await op() }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// Runs body for one caller at a time: a caller that comes while it runs waits for that run's answer instead of
/// starting another. A caller that is cancelled (its time limit ran out) stops waiting at once, and the run goes on
/// for the others; the next caller after it ends starts a new one. So a command that hangs stays one process, however
/// often it is asked for. Only for display: an answer may come from a run that started a little before the call
public final class OneAtATime<T: Sendable>: Sendable {
    private struct Line {
        var running = false
        var next: UInt64 = 0
        var waiters: [UInt64: CheckedContinuation<T, Never>] = [:]
    }

    private let body: @Sendable () async -> T
    private let line = OSAllocatedUnfairLock(initialState: Line())

    public init(_ body: @escaping @Sendable () async -> T) {
        self.body = body
    }

    /// The answer of the run in progress, or of a new one. cancelled is returned to a caller that was cancelled
    public func value(cancelled: T) async -> T {
        let id = line.withLock { l in
            l.next += 1
            return l.next
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
                // Checked under the lock, so that a cancellation either comes before (and is seen here) or finds
                // the waiter to resume
                let start: Bool? = line.withLock { l in
                    if Task.isCancelled { return nil }
                    l.waiters[id] = c
                    if l.running { return false }
                    l.running = true
                    return true
                }
                guard let start else { return c.resume(returning: cancelled) }
                guard start else { return }
                let body = body, line = line
                // Not a child of this caller: its cancellation must not end the run the others wait for
                Task {
                    let value = await body()
                    let waiters = line.withLock { l in
                        defer {
                            l.waiters = [:]
                            l.running = false
                        }
                        return l.waiters
                    }
                    for w in waiters.values { w.resume(returning: value) }
                }
            }
        } onCancel: {
            line.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: cancelled)
        }
    }

    /// Whether a run is in progress (tests)
    var running: Bool { line.withLock { $0.running } }
}

/// How a snapshot for display (xq status, the menu bar, the MCP tools status and sim_list) gathers its facts: each
/// one has a time limit, so that the status always comes within a few seconds, however busy the Mac is.
///
/// Decisions never go through here. What starts a job, lends a simulator or shuts one down (Turn.step, Lending.look,
/// Sims.shutdownIdle and the commands around them) asks ps and simctl itself, waits for the answer, and never reads
/// the kept list of simulators (SimCache). The snapshots that decide something (xq wait, xq sim tidy) are taken with
/// `unlimited`, which waits for every answer as before (a ps already running in the same process is joined, not
/// started again: those are commands of their own, with one snapshot at a time)
public struct Probes: Sendable {
    /// A fact a snapshot may be missing
    public enum Probe: String, Sendable, CaseIterable {
        /// The CPU sample (Resources.measured)
        case cpu
        /// The process table (ps)
        case processes
        /// The list of simulators (xcrun simctl list)
        case simulators
        /// The answer of a policy script
        case policy
        /// The lock of the state file: the state was read, but not tidied
        case lock
    }

    public struct Limits: Equatable, Sendable {
        // ps, simctl and the CPU sample run side by side; the lock is taken once ps has answered, and the policy
        // script is asked last. So a status takes at most max(simulators, processes + lock) + policy: 6 s, and up to
        // a second more while a command that ran out of time is killed (TimeLimit.run).
        /// The sample itself takes half a second
        public var cpu: Duration = .seconds(2)
        /// Usually 0.1 to 0.3 s; on a Mac with a load average around 500 it now and then took 5 to 23 s
        public var processes: Duration = .seconds(3)
        /// Usually 0.2 to 0.7 s on the same Mac
        public var simulators: Duration = .seconds(4)
        public var policy: Duration = .seconds(2)
        public var lock: Duration = .seconds(1)

        public init() {}

        /// The same limit for everything (tests)
        public init(all limit: Duration) {
            cpu = limit
            processes = limit
            simulators = limit
            policy = limit
            lock = limit
        }
    }

    public var cpu: @Sendable () async -> Resources = { await Resources.measured() }
    /// One ps at a time in this process (OneAtATime): the menu bar app asks every few seconds, and on a Mac where ps
    /// hangs for minutes each ask that ran out of time used to leave its ps behind (62 at once from one menu bar app)
    public var processes: @Sendable () async -> ProcTable = { await ProcTable.oneAtATime.value(cancelled: ProcTable([])) }
    public var simulators: @Sendable () async -> [Sim] = { await Sims.list() }
    public var policy: @Sendable (Config, [String: Any]) async -> Policy.Outcome = { await Policy.decide(config: $0, context: $1) }
    public var limits = Limits()

    public init() {}

    /// The probes a snapshot uses. The tests put their own here (a probe that never answers, short limits)
    @TaskLocal public static var current = Probes.live

    /// The real ones
    public static var live: Probes {
        #if DEBUG
        return FakeStuck.apply(to: Probes())
        #else
        return Probes()
        #endif
    }

    /// Runs one probe within its limit (nil: no limit), and notes how long it took. nil when it ran out of time
    static func timed<T: Sendable>(_ probe: Probe, _ limit: Duration?, _ body: @escaping @Sendable () async -> T) async -> (value: T?, ms: Int) {
        let start = ContinuousClock.now
        let value = await TimeLimit.run(limit, body)
        let ms = Int((ContinuousClock.now - start) / .milliseconds(1))
        if value == nil { Log.probes.notice("\(what(probe), privacy: .public) gave no answer within \(ms, privacy: .public) ms") }
        return (value, ms)
    }

    /// A probe as the log and the status name it
    public static func what(_ probe: Probe) -> String {
        switch probe {
        case .cpu: "the CPU sample"
        case .processes: "ps"
        case .simulators: "simctl"
        case .policy: "the policy script"
        case .lock: "the lock of the state"
        }
    }
}

#if DEBUG
/// For tests and demos, in debug builds only: XQ_FAKE_STUCK names the probes that never answer (cpu, processes,
/// simulators, policy; with commas), as on a Mac too busy to answer, and XQ_FAKE_LIMIT gives every time limit in seconds
enum FakeStuck {
    static func apply(to probes: Probes, env: [String: String] = ProcessInfo.processInfo.environment) -> Probes {
        var p = probes
        let stuck = Set((env["XQ_FAKE_STUCK"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        if stuck.contains("cpu") { p.cpu = { await command(); return Resources.current() } }
        if stuck.contains("processes") { p.processes = { await command(); return ProcTable([]) } }
        if stuck.contains("simulators") { p.simulators = { await command(); return [] } }
        // A script is not a command: it stays in this process, and ends with it
        if stuck.contains("policy") { p.policy = { _, _ in try? await Task.sleep(for: .seconds(86_400)); return .builtin } }
        if let s = env["XQ_FAKE_LIMIT"].flatMap(Double.init), s > 0 { p.limits = Probes.Limits(all: .seconds(s)) }
        return p
    }

    /// A command that does not end by itself, as a stuck ps or simctl: the time limit ends it
    static func command() async {
        _ = await Shell.run("/bin/sleep", ["86400"])
    }
}
#endif

/// The last list of simulators, kept in the state folder (last-simulators.json; XQ_HOME moves it with the rest). Every
/// snapshot that lists simulators writes it, and a snapshot whose simctl gives no answer in time shows it, with its
/// age. It is for display only: nothing is lent, booted or shut down from it.
///
/// Several xq processes read and write it at once. A write replaces the file in one step, so a reader never sees half
/// of one; writers take turns (last-simulators.lock, never waited for), and an older list never replaces a newer one
public enum SimCache {
    public struct Kept: Codable, Equatable, Sendable {
        /// When the list was asked for
        public var at: Date
        public var sims: [Sim]
    }

    static var url: URL { Store.directory.appendingPathComponent("last-simulators.json") }
    static var lockURL: URL { Store.directory.appendingPathComponent("last-simulators.lock") }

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

    /// The kept list, nil if there is none (or it cannot be read)
    public static func read() -> Kept? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(Kept.self, from: data)
    }

    /// Keeps a list asked for at `at`. An empty one is not kept (simctl failed, or there is nothing to show), and
    /// neither is one older than the kept one. Returns whether it was written
    @discardableResult
    public static func store(_ sims: [Sim], at: Date) -> Bool {
        guard !sims.isEmpty, (try? Store.ensureDirectory()) != nil else { return false }
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // Someone else is writing a list as fresh as this one: no need to wait
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
        defer { flock(fd, LOCK_UN) }
        if let kept = read(), kept.at > at { return false }
        guard let data = try? encoder.encode(Kept(at: at, sims: sims)) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}
