import Foundation
import os
import Subprocess
import System

/// One process (from ps)
public struct Proc: Equatable, Sendable {
    public var pid: Int32
    public var ppid: Int32
    public var args: String
    /// Seconds it has been running
    public var elapsed: Int
    /// CPU (%; 100 is one core)
    public var cpu: Double
    /// Memory (KB)
    public var rssKB: Int

    public init(pid: Int32, ppid: Int32, args: String, elapsed: Int = 0, cpu: Double = 0, rssKB: Int = 0) {
        self.pid = pid
        self.ppid = ppid
        self.args = args
        self.elapsed = elapsed
        self.cpu = cpu
        self.rssKB = rssKB
    }

    /// Converts ps etime ([[dd-]hh:]mm:ss) to seconds
    static func seconds(etime: Substring) -> Int {
        var days = 0
        var rest = etime
        if let dash = rest.firstIndex(of: "-") {
            days = Int(rest[..<dash]) ?? 0
            rest = rest[rest.index(after: dash)...]
        }
        let nums = rest.split(separator: ":").map { Int($0) ?? 0 }
        return days * 86_400 + nums.reduce(0) { $0 * 60 + $1 }
    }

    /// Executable name (last path component)
    public var command: String {
        let first = args.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        return (first as NSString).lastPathComponent
    }

    /// The -derivedDataPath of xcodebuild
    public var derivedDataPath: String? {
        let t = args.split(separator: " ").map(String.init)
        guard let i = t.firstIndex(of: "-derivedDataPath"), i + 1 < t.count else { return nil }
        return t[i + 1]
    }

    /// xcodebuild that only runs tests (see XcodeAction.testsOnly)
    public var isTest: Bool { XcodeAction.testsOnly(args.split(separator: " ").map(String.init)) }

    /// Only runs tests that are already built (see XcodeAction.readsProductsOnly)
    public var readsProductsOnly: Bool { XcodeAction.readsProductsOnly(args.split(separator: " ").map(String.init)) }

    /// Display name (the script name for scripts)
    public var displayName: String { names.last ?? command }

    static let interpreters: Set<String> = ["zsh", "bash", "sh", "python3", "python", "env", "nice", "ruby", "node"]

    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish"]

    /// The script file a shell runs, from the shell's exact arguments: "/bin/bash Tools/shots.sh" → "Tools/shots.sh".
    /// nil for anything else: not a shell, an interactive or login shell (no file), or a shell given its commands with
    /// -c or -s (as an agent's command tool does for every command)
    public static func shellScript(_ argv: [String]) -> String? {
        guard let first = argv.first else { return nil }
        let name = (first.hasPrefix("-") ? String(first.dropFirst()) : first) as NSString
        guard shells.contains(name.lastPathComponent) else { return nil }
        var i = 1
        while i < argv.count {
            let a = argv[i]
            if a == "--" { return i + 1 < argv.count ? argv[i + 1] : nil }
            if ["-o", "+o", "--rcfile", "--init-file"].contains(a) { i += 2; continue }
            if a.hasPrefix("--") { i += 1; continue }
            if a.hasPrefix("-") || a.hasPrefix("+") {
                // A cluster of short options: -c (commands in an argument) and -s (commands from standard input)
                if a.dropFirst().contains(where: { $0 == "c" || $0 == "s" }) { return nil }
                // -eo pipefail: the option name comes next
                i += a.count > 1 && a.hasSuffix("o") && !a.contains(" ") ? 2 : 1
                continue
            }
            return a
        }
        return nil
    }

    /// Names matched against the watch list: the command, and the name of a script run by a shell etc. (/bin/zsh Tools/uitest.sh → uitest.sh)
    public var names: [String] {
        let tokens = args.split(separator: " ").prefix(6).map { (String($0) as NSString).lastPathComponent }
        guard let first = tokens.first else { return [] }
        guard Self.interpreters.contains(first) else { return [first] }
        // Skip things like nice -n 10 / env A=B and take the first non-option
        let script = tokens.dropFirst().first {
            !$0.hasPrefix("-") && !$0.contains("=") && Int($0) == nil && !Self.interpreters.contains($0)
        }
        return [first] + (script.map { [$0] } ?? [])
    }
}

/// A list of processes
public struct ProcTable: Sendable {
    public var procs: [Proc]
    /// When the snapshot was started. Jobs and leases added after this are not considered dead even if missing from the table
    public var taken: Date
    /// A real table (from ps): double-check with kill(pid, 0) before declaring a process dead
    public var real = false

    /// Read from ps on this Mac (current()): a parent missing from it may be asked of the kernel
    var live = false

    /// ps gave no list (current()): the table is empty, and that says nothing about what runs
    public var failed = false

    public init(_ procs: [Proc], taken: Date = Date()) {
        self.procs = procs
        self.taken = taken
    }

    /// Whether a process is dead: not in the table and, for a real table, not found by kill(pid, 0) either
    public func dead(_ pid: Int32) -> Bool {
        if alive(pid) { return false }
        if real, kill(pid, 0) == 0 || errno == EPERM {
            let (count, highest, at) = (procs.count, procs.map(\.pid).max() ?? 0, taken.formatted(.iso8601))
            Log.tidy.notice("""
                kept pid \(pid, privacy: .public): missing from the table but kill(pid, 0) says it is alive \
                (\(count, privacy: .public) entries, taken at \(at, privacy: .public), highest pid \(highest, privacy: .public))
                """)
            return false
        }
        return true
    }

    /// current() for display, one ps at a time (Probes.processes)
    static let oneAtATime = OneAtATime { await ProcTable.current() }

    /// Current processes (/bin/ps -axo pid=,ppid=,etime=,%cpu=,rss=,args=). ps can fail on a Mac out of processes
    /// or memory: it cannot be started, or ends without its list. A list without this process in it is no answer, so
    /// ps is asked again (attempts in all); then the table is `failed` and empty. An empty list used to count as
    /// "nothing runs", so a simulator in use outside xq could be shut down or lent
    public static func current(attempts: Int = 3,
                               ps: @escaping @Sendable () async -> String? = {
                                   await Shell.run("/bin/ps", ["-axo", "pid=,ppid=,etime=,%cpu=,rss=,args="])
                               }) async -> ProcTable {
        let me = getpid()
        let attempts = max(1, attempts)
        for attempt in 1...attempts {
            let t = Date()
            var table = parse(await ps() ?? "")
            table.taken = t
            table.real = true
            if table.alive(me) { return table }
            Log.probes.notice("ps gave no list of processes (\(attempt, privacy: .public) of \(attempts, privacy: .public))")
            guard attempt < attempts, (try? await Task.sleep(for: .milliseconds(300 * attempt))) != nil else { break }
        }
        var failed = ProcTable([])
        failed.failed = true
        return failed
    }

    /// current() until ps gives a list: for decisions (starting a job, lending a simulator), which wait rather than
    /// act on no list. Cancellation ends the wait
    public static func answered(retry: Duration = .seconds(2), ps: (@Sendable () async -> String?)? = nil) async throws -> ProcTable {
        while true {
            let table = if let ps { await current(ps: ps) } else { await current() }
            if !table.failed { return table }
            try await Task.sleep(for: retry)
        }
    }

    static func parse(_ out: String) -> ProcTable {
        var list: [Proc] = []
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
            guard parts.count >= 5, let pid = Int32(parts[0]), let ppid = Int32(parts[1]) else { continue }
            list.append(Proc(pid: pid, ppid: ppid, args: parts.count > 5 ? String(parts[5]) : "", elapsed: Proc.seconds(etime: parts[2]),
                             cpu: Double(parts[3]) ?? 0, rssKB: Int(parts[4]) ?? 0))
        }
        var table = ProcTable(list)
        table.live = true
        return table
    }

    /// CPU (cores) and memory (GB) used by a job: the command's descendants and the processes inside its borrowed simulators.
    /// Memory sums each process's phys_footprint (the "Memory" column in Activity Monitor).
    /// Summing RSS would count shared pages (simulator frameworks etc.) many times and come out far too large.
    /// RSS is used only for processes whose footprint cannot be read
    public func usage(of root: Int32, sims: [String], footprint: (Int32) -> UInt64? = Memory.footprint) -> (cores: Double, gb: Double) {
        usage(of: [root], sims: sims, footprint: footprint)
    }

    /// The same for several roots (a take with several xq runs inside it); a process under two of them counts once
    public func usage(of roots: [Int32], sims: [String], footprint: (Int32) -> UInt64? = Memory.footprint) -> (cores: Double, gb: Double) {
        var set: [Int32: Proc] = [:]
        for root in roots {
            if let r = procs.first(where: { $0.pid == root }) { set[r.pid] = r }
            for p in descendants(of: root) { set[p.pid] = p }
        }
        // Simulators: the launchd_sim for that UDID and its descendants
        for s in procs where s.command == "launchd_sim" && sims.contains(where: { s.args.localizedCaseInsensitiveContains($0) }) {
            set[s.pid] = s
            for p in descendants(of: s.pid) { set[p.pid] = p }
        }
        let cores = set.values.reduce(0) { $0 + $1.cpu } / 100
        let bytes = set.values.reduce(UInt64(0)) { $0 + (footprint($1.pid) ?? UInt64($1.rssKB) * 1024) }
        return (cores, Double(bytes) / 1_073_741_824)
    }

    public func alive(_ pid: Int32) -> Bool { procs.contains { $0.pid == pid } }

    /// When the newest installed app running inside each simulator started (their paths contain
    /// /Devices/<UDID>/data/Containers/Bundle/Application/). If one is running, someone may be using it (some people
    /// run apps without borrowing through xq)
    public func simAppStarts(_ udids: [String]) -> [String: Date] {
        var out: [String: Date] = [:]
        for p in procs where p.args.contains("/data/Containers/Bundle/Application/") {
            let started = started(p)
            for u in udids where p.args.localizedCaseInsensitiveContains("/Devices/\(u)/") { out[u] = max(out[u] ?? started, started) }
        }
        return out
    }

    /// Processes using a simulator: those with the UDID in their arguments (xcodebuild -destination id=, simctl recording or
    /// launching, a helper such as idb_companion --udid, etc.). Includes those of jobs inside xq. Excludes processes inside the
    /// simulator (launchd_sim and its descendants, whose paths contain the UDID)
    public func simUsers(_ udids: [String]) -> [String: [Proc]] {
        var inside = Set<Int32>()
        for s in procs where s.command == "launchd_sim" {
            inside.insert(s.pid)
            for p in descendants(of: s.pid) { inside.insert(p.pid) }
        }
        var out: [String: [Proc]] = [:]
        for p in procs where !inside.contains(p.pid) {
            for u in udids where p.args.localizedCaseInsensitiveContains(u) { out[u, default: []].append(p) }
        }
        return out
    }

    /// When a process started (to the second, from ps etime)
    public func started(_ p: Proc) -> Date { taken.addingTimeInterval(-Double(p.elapsed)) }

    /// Cores used by builds and simulators: roots (xq jobs, xcodebuild outside xq, etc.) and their descendants,
    /// booted simulators (launchd_sim and its descendants), and simulator services such as rendering (anything inside CoreSimulator)
    public func buildCores(roots: [Int32]) -> Double {
        var set: [Int32: Proc] = [:]
        for r in roots {
            if let p = procs.first(where: { $0.pid == r }) { set[p.pid] = p }
            for p in descendants(of: r) { set[p.pid] = p }
        }
        for s in procs where s.command == "launchd_sim" {
            set[s.pid] = s
            for p in descendants(of: s.pid) { set[p.pid] = p }
        }
        for p in procs where p.args.contains("/CoreSimulator.framework/") { set[p.pid] = p }
        return set.values.reduce(0) { $0 + $1.cpu } / 100
    }

    /// When a process started, asked of the kernel (nil if there is no such process). Unlike ps, it never misses one
    /// pid and its ancestors, from the kernel alone (no ps)
    public static func kernelAncestors(of pid: Int32) -> [Int32] {
        var out: [Int32] = [pid]
        var p = pid
        while let q = parentPid(of: p), q > 1, !out.contains(q) {
            out.append(q)
            p = q
        }
        return out
    }

    /// The exact arguments of a running process of this user (argv, with spaces and quotes kept), from the kernel.
    /// ps joins them with spaces, which loses "platform=iOS Simulator,name=iPhone 17e"
    public static func arguments(of pid: Int32) -> [String]? {
        guard pid > 1 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = MemoryLayout<Int32>.size
        // The executable's path, then padding, then argv
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }
        var out: [String] = []
        while out.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            out.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return out.count == argc ? out : nil
    }

    /// The parent of a running process, from the kernel
    public static func parentPid(of pid: Int32) -> Int32? {
        guard pid > 1 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return info.kp_eproc.e_ppid
    }

    public static func startTime(of pid: Int32) -> Date? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        let t = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }

    /// All descendants of pid
    public func descendants(of pid: Int32) -> [Proc] {
        var children: [Int32: [Proc]] = [:]
        for p in procs { children[p.ppid, default: []].append(p) }
        var out: [Proc] = []
        var stack = [pid]
        while let p = stack.popLast() {
            for c in children[p] ?? [] where c.pid != pid {
                out.append(c)
                stack.append(c.pid)
            }
        }
        return out
    }

    /// Walks up the parents of pid (including pid itself)
    public func ancestors(of pid: Int32) -> [Int32] {
        let parent = Dictionary(procs.map { ($0.pid, $0.ppid) }, uniquingKeysWith: { a, _ in a })
        var out: [Int32] = [pid]
        var p = pid
        // ps sometimes leaves a process out: then the kernel is asked (a process that has exited has no parent left)
        while let q = parent[p] ?? (live ? Self.parentPid(of: p) : nil), q > 1, !out.contains(q) {
            out.append(q)
            p = q
        }
        return out
    }

    /// Watched processes running outside xq (xcodebuild etc.).
    /// Excludes descendants of managedRoots (running jobs).
    /// Also excludes ancestors of waiters (the xq run of waiting or running jobs): a script that uses xq inside
    /// is respecting the queue while it is queued in xq (it must not wait for itself, and scripts must not wait on each other)
    public func foreign(watch: [String], managedRoots: [Int32], waiters: [Int32] = []) -> [Proc] {
        let cooperating = Set(waiters.flatMap { ancestors(of: $0) })
        return procs.filter { p in
            p.names.contains(where: watch.contains) && !cooperating.contains(p.pid)
                && !ancestors(of: p.pid).contains(where: managedRoots.contains)
        }
    }

    /// Entries of list with no ancestor in list (a script and the xcodebuild inside it count as one)
    public func roots(of list: [Proc]) -> [Proc] {
        let pids = Set(list.map(\.pid))
        return list.filter { p in !ancestors(of: p.pid).dropFirst().contains(where: pids.contains) }
    }

    /// For display, folds children with the same name as their parent (a script's subshells)
    public static func collapsed(_ list: [Proc]) -> [Proc] {
        let byPid = Dictionary(list.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        return list.filter { p in
            guard let parent = byPid[p.ppid] else { return true }
            return parent.names != p.names
        }
    }
}

/// Process memory
public enum Memory {
    /// phys_footprint (bytes), or nil if it cannot be read
    public static func footprint(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return r == 0 ? info.ri_phys_footprint : nil
    }
}

/// Runs an external command and returns its standard output (swift-subprocess; no stdin, stderr discarded)
public enum Shell {
    public static func run(_ path: String, _ args: [String], env: [String: String]? = nil) async -> String? {
        do {
            let r = try await Subprocess.run(.path(FilePath(path)), arguments: Arguments(args), environment: environment(env),
                                             output: .string(limit: 64 << 20), error: .discarded)
            return r.standardOutput
        } catch {
            return nil
        }
    }

    /// Environment variables (nil inherits this process's)
    public static func environment(_ env: [String: String]?) -> Environment {
        guard let env else { return .inherit }
        var d: [Environment.Key: String] = [:]
        for (k, v) in env {
            if let key = Environment.Key(rawValue: k) { d[key] = v }
        }
        return .custom(d)
    }
}
