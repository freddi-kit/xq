import Foundation
import os

/// Simulators a running job turns out to use: its processes (a script's xcodebuild -destination, or simctl with a
/// UDID) name one the job did not borrow. A free one is lent to the job then, for the rest of it; one lent to someone
/// else cannot be taken back from the running job, so it is noted (simConflict)
public enum LateSims {
    public struct Found: Equatable, Sendable {
        public var sim: Sim
        /// What names it: "xcodebuild -destination" or "simctl"
        public var how: String
    }

    /// Whether a process's arguments may name a simulator (before asking simctl for the list)
    public static func mayName(_ argv: [String]) -> Bool {
        if argv.contains(where: XcodeAction.isXcodebuild) { return !Destinations.specs(argv).isEmpty }
        return argv.contains { ($0 as NSString).lastPathComponent == "simctl" }
    }

    /// The simulators named by the arguments of the given processes (argv lists, as the kernel gives them)
    public static func used(_ argvs: [[String]], sims: [Sim]) -> [Found] {
        var out: [Found] = []
        for argv in argvs {
            if argv.contains(where: XcodeAction.isXcodebuild) {
                for s in Destinations.find(argv, in: sims).sims where !out.contains(where: { $0.sim.udid == s.udid }) {
                    out.append(Found(sim: s, how: "xcodebuild -destination"))
                }
            } else if argv.contains(where: { ($0 as NSString).lastPathComponent == "simctl" }) {
                for a in argv {
                    guard let s = sims.first(where: { $0.udid.caseInsensitiveCompare(a) == .orderedSame }),
                          !out.contains(where: { $0.sim.udid == s.udid }) else { continue }
                    out.append(Found(sim: s, how: "simctl"))
                }
            }
        }
        return out
    }

    /// Lends the free simulators found to running job id, and notes the rest once each. mine: simulators the job
    /// may use as they are (its own script's loans). Returns the notes added
    public static func borrow(_ found: [Found], job id: Int, mine: Set<String>, config: Config, in s: inout State,
                              now: Date = Date()) -> [Job.Note] {
        guard let i = s.jobs.firstIndex(where: { $0.id == id && $0.phase == .running }) else { return [] }
        var added: [Job.Note] = []
        func note(_ n: Job.Note) {
            guard !s.jobs[i].notes.contains(n) else { return }
            s.jobs[i].notes.append(n)
            added.append(n)
        }
        for f in found where !s.jobs[i].sims.contains(f.sim.udid) && !mine.contains(f.sim.udid) {
            let name = f.sim.name
            if let l = s.leases.first(where: { $0.udid == f.sim.udid }) {
                note(.init("simConflict", "\(name) is used by \(f.how) in this job but is lent to \(l.holder): both use it now. "
                           + "Next time borrow it before the job starts (xq run --sim \"\(name)\")"))
                Log.sims.error("#\(id, privacy: .public) uses \(f.sim.udid, privacy: .public), which is lent to \(l.holder, privacy: .public)")
            } else if config.neverLends(f.sim.udid) {
                note(.init("simNeverLent", "\(name) is used by \(f.how) in this job but is never lent (neverUse in the config), so it is not borrowed"))
            } else {
                // Free: it is the job's from now on. Anyone waiting for it waits for the job, which is using it already
                s.leases.append(Lease(udid: f.sim.udid, name: name, label: "#\(id) \(s.jobs[i].label)", jobId: id, since: now))
                s.jobs[i].sims.append(f.sim.udid)
                note(.init("simFound", "\(name) is used by \(f.how) in this job, so it is borrowed now, for the rest of the job"))
                Log.sims.notice("#\(id, privacy: .public) borrowed \(f.sim.udid, privacy: .public) while running (\(f.how, privacy: .public))")
            }
        }
        return added
    }
}
