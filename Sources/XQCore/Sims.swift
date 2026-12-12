import Foundation
import os

/// One simulator (xcrun simctl list devices available -j)
public struct Sim: Codable, Equatable, Sendable {
    public var udid: String
    public var name: String
    /// e.g. com.apple.CoreSimulator.SimRuntime.iOS-27-0
    public var runtime: String
    public var booted: Bool

    public init(udid: String, name: String, runtime: String, booted: Bool) {
        self.udid = udid
        self.name = name
        self.runtime = runtime
        self.booted = booted
    }

    /// e.g. iOS 27.0 (for display)
    public var os: String {
        let r = runtime.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "")
        guard let dash = r.firstIndex(of: "-") else { return r }
        return r[..<dash] + " " + r[r.index(after: dash)...].replacingOccurrences(of: "-", with: ".")
    }
}

#if DEBUG
/// For tests, in debug builds only: XQ_FAKE_SIMULATORS names a JSON file shaped like the output of
/// `xcrun simctl list devices available -j`. While it is set, xq lists the simulators in that file, and booting or
/// shutting one down only changes its "state" there: simctl never runs, so no real simulator is touched
enum FakeSims {
    static var url: URL? {
        guard let p = ProcessInfo.processInfo.environment["XQ_FAKE_SIMULATORS"], !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p)
    }

    /// The simulators in the file, or nil when XQ_FAKE_SIMULATORS is not set
    static func list() -> [Sim]? {
        guard let url else { return nil }
        return locked(url) { (try? Data(contentsOf: url)).map(Sims.parse) ?? [] }
    }

    /// Marks one booted or shut down in the file; false when XQ_FAKE_SIMULATORS is not set
    static func set(_ udid: String, booted: Bool) -> Bool {
        guard let url else { return false }
        locked(url) {
            guard let data = try? Data(contentsOf: url),
                  var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var devices = root["devices"] as? [String: [[String: Any]]] else { return }
            for (runtime, list) in devices {
                devices[runtime] = list.map { d in
                    guard (d["udid"] as? String)?.caseInsensitiveCompare(udid) == .orderedSame else { return d }
                    var d = d
                    d["state"] = booted ? "Booted" : "Shutdown"
                    return d
                }
            }
            root["devices"] = devices
            if let out = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: url, options: .atomic)
            }
        }
        return true
    }

    /// Several xq processes may read and write the file at once
    private static func locked<T>(_ url: URL, _ body: () -> T) -> T {
        let fd = open(url.path + ".lock", O_CREAT | O_RDWR, 0o644)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        return body()
    }
}
#else
/// Release builds ignore XQ_FAKE_SIMULATORS
enum FakeSims {
    static func list() -> [Sim]? { nil }
    static func set(_ udid: String, booted: Bool) -> Bool { false }
}
#endif

public enum Sims {
    /// xcode: list with this Xcode's simctl (nil uses the normally selected Xcode)
    public static func list(xcode: Xcode? = nil) async -> [Sim] {
        if let fake = FakeSims.list() { return fake }
        let x: Xcode? = if let xcode { xcode } else { try? await Xcodes.resolve() }
        guard let out = await Shell.run("/usr/bin/xcrun", ["simctl", "list", "devices", "available", "-j"], env: Xcodes.environment(for: x)),
              let data = out.data(using: .utf8) else { return [] }
        return parse(data)
    }

    static func parse(_ data: Data) -> [Sim] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = root["devices"] as? [String: [[String: Any]]] else { return [] }
        var out: [Sim] = []
        for (runtime, list) in devices {
            for d in list {
                guard let udid = d["udid"] as? String, let name = d["name"] as? String else { continue }
                out.append(Sim(udid: udid, name: name, runtime: runtime, booted: (d["state"] as? String) == "Booted"))
            }
        }
        return out.sorted { ($0.name, $0.runtime) < ($1.name, $1.runtime) }
    }

    /// One simulator by name, UDID, or the first characters of a UDID (as xq status shows them; it must name only
    /// one). If several share the name, the newest OS wins
    public static func resolve(_ key: String, in sims: [Sim]) -> Sim? {
        if let s = sims.first(where: { $0.udid.caseInsensitiveCompare(key) == .orderedSame }) { return s }
        let named = sims.filter { $0.name == key }
        if !named.isEmpty { return named.max { $0.runtime.compare($1.runtime, options: .numeric) == .orderedAscending } }
        guard key.count >= 4 else { return nil }
        let prefixed = sims.filter { $0.udid.lowercased().hasPrefix(key.lowercased()) }
        return prefixed.count == 1 ? prefixed[0] : nil
    }

    public enum PickError: Error, Equatable, CustomStringConvertible {
        case noSuch(String)
        case neverLent(Sim)

        public var description: String {
            switch self {
            case .noSuch(let k): "no such simulator: \(k)"
            case .neverLent(let s): "\(s.name) (\(s.udid.prefix(8))) is never lent (neverUse in the config)"
            }
        }
    }

    /// The simulators that keys name for a job or a turn (xq run --sim, xq take --sim, the MCP tool take), each once,
    /// as resolve takes them. "all" names every simulator except those in neverUse; all is then true
    public static func pick(_ keys: [String], in sims: [Sim], config: Config) throws(PickError) -> (sims: [Sim], all: Bool) {
        if keys.contains(where: { $0.lowercased() == "all" }) { return (sims.filter { !config.neverLends($0.udid) }, true) }
        var out: [Sim] = []
        for k in keys {
            guard let s = resolve(k, in: sims) else { throw .noSuch(k) }
            if config.neverLends(s.udid) { throw .neverLent(s) }
            if !out.contains(s) { out.append(s) }
        }
        return (out, false)
    }

    /// Boots the simulator if it is shut down and waits until it has finished booting (returns at once if already booted)
    public static func boot(_ udid: String, xcode: Xcode?) async {
        if FakeSims.set(udid, booted: true) {
            Log.sims.notice("booted \(udid, privacy: .public) (XQ_FAKE_SIMULATORS)")
            return
        }
        let env = Xcodes.environment(for: xcode)
        let start = Date()
        Log.sims.info("booting \(udid, privacy: .public)")
        let boot = await Shell.run("/usr/bin/xcrun", ["simctl", "boot", udid], env: env)
        let status = await Shell.run("/usr/bin/xcrun", ["simctl", "bootstatus", udid, "-b"], env: env)
        let took = Date().timeIntervalSince(start)
        if boot != nil, status != nil {
            Log.sims.notice("booted \(udid, privacy: .public) in \(took, format: .fixed(precision: 1), privacy: .public) s")
        } else {
            Log.sims.error("could not run simctl to boot \(udid, privacy: .public)")
        }
    }

    public static func shutdown(_ udid: String, xcode: Xcode?) async {
        if FakeSims.set(udid, booted: false) {
            Log.sims.notice("shut down \(udid, privacy: .public) (XQ_FAKE_SIMULATORS)")
            return
        }
        let ok = await Shell.run("/usr/bin/xcrun", ["simctl", "shutdown", udid], env: Xcodes.environment(for: xcode)) != nil
        if ok {
            Log.sims.notice("shut down \(udid, privacy: .public)")
        } else {
            Log.sims.error("could not run simctl to shut down \(udid, privacy: .public)")
        }
    }

    /// Shuts down unused simulators (called by the menu bar app whenever it lists simulators), and those only waiting
    /// jobs hold (Config.idleShutdownWhileWaiting). Returns the ones shut down. While shutting down, a lease labeled as
    /// such is added so anyone trying to borrow them, and any job that uses them, waits (then boots them).
    /// procs: a fresh process table if the caller already has one
    public static func shutdownIdle(sims: [Sim], procs given: ProcTable? = nil) async -> [Sim] {
        let procs: ProcTable
        if let given, given.real, !given.failed { procs = given } else { procs = await ProcTable.current() }
        // Without a list of processes nothing is known to be unused: skip this round
        if procs.failed {
            Log.sims.notice("idle shutdown skipped: ps gave no list of processes")
            return []
        }
        let cfg = Store.config()
        let me = ProcessInfo.processInfo.processIdentifier
        let label = "xq (idle shutdown)"
        let targets: [Sim] = (try? Store.update { s in
            Scheduler.tidy(&s, procs: procs)
            let t = Scheduler.idleSims(&s, sims: sims, procs: procs, config: cfg)
            for sim in t {
                s.leases.append(Lease(udid: sim.udid, name: sim.name, label: label, until: Date().addingTimeInterval(180), ownerPid: me,
                                     shutdown: true))
            }
            return t
        }) ?? []
        guard !targets.isEmpty else { return [] }
        for t in targets {
            let what = "\(t.name) (\(t.os), \(t.udid))"
            Log.sims.notice("idle shutdown of \(what, privacy: .public): unused for \(cfg.idleShutdownMinutes, privacy: .public) min")
        }
        let xcode = try? await Xcodes.resolve()
        for t in targets { await shutdown(t.udid, xcode: xcode) }
        _ = try? Store.update { s in
            s.leases.removeAll { l in l.label == label && l.ownerPid == me && targets.contains { $0.udid == l.udid } }
        }
        return targets
    }

    /// Shuts down one booted simulator now, by hand (the menu's Shut down). Refused while it is lent, a job has it, someone
    /// waits for it, or it is in keepBooted (Scheduler.shutdownBlocker). While shutting down, a lease labeled as such is
    /// added so anyone trying to borrow it waits. by: who did it, for the log
    public static func shutdownNow(_ sim: Sim, by: String) async throws {
        let procs = await ProcTable.current()
        if procs.failed { throw XQError.sim("\(sim.name) is not shut down: ps gave no list of processes, so who uses it is unknown") }
        let cfg = Store.config()
        let me = ProcessInfo.processInfo.processIdentifier
        let label = "xq (shutting down)"
        let why: String? = try Store.update { s in
            Scheduler.tidy(&s, procs: procs)
            if let why = Scheduler.shutdownBlocker(sim.udid, state: s, config: cfg) { return why }
            s.leases.append(Lease(udid: sim.udid, name: sim.name, label: label, until: Date().addingTimeInterval(180), ownerPid: me,
                                     shutdown: true))
            return nil
        }
        if let why { throw XQError.sim("\(sim.name) is not shut down: \(why)") }
        let what = "\(sim.name) (\(sim.os), \(sim.udid))"
        Log.sims.notice("shutting down \(what, privacy: .public) by hand (\(by, privacy: .public))")
        await shutdown(sim.udid, xcode: try? await Xcodes.resolve())
        _ = try? Store.update { s in s.leases.removeAll { $0.label == label && $0.ownerPid == me && $0.udid == sim.udid } }
    }

    /// Simulators used by xcodebuild etc. outside xq (those with the UDID in their arguments)
    public static func usedBy(_ procs: [Proc], sims: [Sim]) -> [String: Proc] {
        var out: [String: Proc] = [:]
        for p in procs {
            for s in sims where p.args.localizedCaseInsensitiveContains(s.udid) { out[s.udid] = p }
        }
        return out
    }
}
