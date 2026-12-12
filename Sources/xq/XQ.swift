import ArgumentParser
import Foundation
import os
import XQCore

/// xq: a queue for xcodebuild and friends, and a lending desk for simulators.
/// Every project and every session on this Mac shares the same state under ~/Library/Application Support/xq/.
@main
struct XQ: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xq",
        abstract: "Queue xcodebuild and other heavy commands, and lend simulators, across projects and sessions.",
        discussion: """
            Your settings live in ~/.xq, a project's in its .xq folder, and the queue's state in \
            ~/Library/Application Support/xq/ (XQ_HOME holds all of it instead, for experiments).

            The admission rule ("policy") and the config file can be switched with `xq policy use` and \
            `xq config use`, from the menu bar, or per process with XQ_POLICY and XQ_CONFIG.
            """,
        version: XQVersion.current,
        subcommands: [
            RunCommand.self, TakeCommand.self, GiveCommand.self, StatusCommand.self, WaitCommand.self, CancelCommand.self, FrontCommand.self,
            AdmitCommand.self, HoldCommand.self, ReleaseCommand.self,
            SimCommand.self, HistoryCommand.self, XcodeCommand.self, ConfigCommand.self, PolicyCommand.self,
            LogCommand.self, MCPCommand.self, GuideCommand.self,
        ]
    )

    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        try? Store.writeDefaultConfigIfMissing()
        do {
            var command = try parseAsRoot()
            if var async = command as? AsyncParsableCommand {
                try await async.run()
            } else {
                try command.run()
            }
        } catch {
            exit(withError: error)
        }
    }
}

// MARK: - status

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "Show running and waiting jobs, simulators and recent history.",
        discussion: """
            It answers within a few seconds, however busy the Mac is: the CPU sample, ps, simctl, a policy script \
            and the lock of the state each have a time limit. What gave no answer in time is said so in its place \
            (`CPU unknown (took too long)`, `Simulators (as of 42 sec ago, simctl took too long):`), and \
            `xq log --category probes` shows which one it was.

            --json writes the same snapshot as one JSON object, for scripts. Its field names are stable (see \
            docs/how-it-works.md, "Machine-readable status"), and `schema` says which shape it is. What gave no \
            answer in time is named in `late` there.
            """,
        aliases: ["st"])

    @Flag(help: "Write the status as one JSON object instead of text.")
    var json = false

    @Flag(help: "Skip the CPU sample, simctl and the policy script: the simulators are the last list xq kept, with its age.")
    var fast = false

    func run() async throws {
        let snap = await Snapshot.take(fast: fast)
        output(json ? jsonText(StatusReport(snap)) : Format.report(snap))
    }
}

// MARK: - wait

struct WaitCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Wait until no job runs or waits, including xcodebuild running outside xq, or until one number is done.",
        discussion: """
            With a number, waits for that job or turn to end, or for that simulator's wait and loan (xq sim take) to \
            end. Without one, simulators lent with xq sim take do not count: their loans can last an hour. Neither \
            do waits to borrow one, which xq status counts under Waiting.
            """)

    @Argument(help: "Wait only for this number (a job, a turn, or a simulator loan).")
    var number: JobNumber?

    @Option(help: .hidden)
    var job: Int?

    @Option(help: "Seconds the queue must stay empty before it counts as idle (covers gaps between devices).")
    var settle: Double = 10

    func run() async throws {
        var last = ""
        var quietSince: Date?
        let start = Date()
        let job = number?.id ?? self.job
        // Inside a job or a turn, or holding a loan: waiting for it, or for the whole queue (which waits for it too),
        // would never end
        let st = Store.readState()
        if !st.running.isEmpty || !st.leases.isEmpty {
            let procs = await ProcTable.current()
            let jobId = ProcessInfo.processInfo.environment["XQ_JOB_ID"].flatMap(Int.init)
            if let own = Turn.inside(getpid(), jobId: jobId, state: st, procs: procs), job == nil || job == own.id {
                fail("inside #\(own.id) \(own.label): waiting for \(job == nil ? "the queue to empty" : "it") would wait for "
                     + "this \(own.isTake ? "turn" : "job") too, which never ends while this runs"
                     + (job == nil ? " (give the number of the job to wait for: xq wait <number>)" : ""), code: 1)
            }
            let loans = Turn.loansAbove(getpid(), jobId: jobId, state: st, procs: procs)
            if let job, let l = loans.first(where: { $0.id == job }) {
                fail("\(l.holder) is yours (this shell's, or named by XQ_JOB_ID): waiting for it would never end "
                     + "(return it with xq sim give \(job))", code: 1)
            }
            let own = Turn.inside(getpid(), jobId: jobId, state: st, procs: procs)
            if let job, Scheduler.waitsOn(job, own: own, loans: loans, state: st, procs: procs, config: Store.config()) {
                let what = own.map { "#\($0.id) \($0.label), which this shell runs inside" } ?? "a simulator loan this shell holds"
                fail("#\(job) waits for \(what): waiting for it would never end while this runs", code: 1)
            }
            // An agent's turn above this shell: entered only with XQ_JOB_ID, so it is not known to be this one's. If
            // it is, waiting for the queue to empty, or for that turn, would never end
            for t in Turn.agentTakes(above: getpid(), state: st, procs: procs) where job == nil || job == t.id {
                fail("#\(t.id) \(t.label) is an agent's turn held above this shell, and \(job == nil ? "the queue waits" : "it is held") "
                     + "until it is given back. If it is yours, give it back first (the MCP tool give); otherwise wait for "
                     + "one job: xq wait <number>", code: 1)
            }
        }
        while true {
            // What this decides (the queue is empty) must rest on a real process table: no time limit
            let snap = await Snapshot.take(sims: false, policy: false, unlimited: true)
            let busy: String?
            if let job {
                let st = snap.state
                busy = st.jobs.first { $0.id == job }.map { "#\($0.id) \($0.label) (\($0.phase == .running ? "running" : "waiting"))" }
                    ?? st.simWaits.first { $0.id == job }.map { "#\($0.id) \($0.label) (waiting for \($0.name))" }
                    ?? st.leases.first { $0.id == job }.map { "\($0.holder) (has \($0.name))" }
            } else if !snap.idle {
                var parts = snap.state.running.map { "#\($0.id) \($0.label)" }
                // Only the jobs: a wait to borrow a simulator is not waited for here (Snapshot.idle)
                if let jobs = Format.plural(snap.counts.waitingJobs, "job") { parts.append("\(jobs) waiting") }
                parts += ProcTable.collapsed(snap.foreign).map { "\($0.displayName) pid \($0.pid) outside xq" }
                busy = parts.joined(separator: ", ")
            } else {
                busy = nil
            }
            if let busy {
                quietSince = nil
                if busy != last { say("waiting: \(busy)"); last = busy }
            } else {
                if job != nil { break }
                if quietSince == nil { quietSince = Date() }
                if let q = quietSince, Date().timeIntervalSince(q) >= settle { break }
            }
            try? await Task.sleep(for: .seconds(job == nil && busy == nil ? 1 : 5))
        }
        say("free (waited \(Format.duration(Int(Date().timeIntervalSince(start)))))")
    }
}

// MARK: - cancel / front / admit / hold / release

/// "12" or "#12"
struct JobNumber: ExpressibleByArgument {
    var id: Int
    init?(argument: String) {
        guard let n = Int(argument.trimmingCharacters(in: CharacterSet(charactersIn: "#"))) else { return nil }
        id = n
    }
}

struct CancelCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cancel", abstract: "Stop a running job, or withdraw a waiting one. A turn is taken back.",
        discussion: """
            A job's xq run gets SIGTERM and passes it to the command. A turn (xq take, the MCP tool take) runs no \
            command: it is taken back, and nothing is signalled. A simulator's wait or loan is given back with xq \
            sim give instead.
            """)

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    @Flag(help: "Kill the command and all its descendants with SIGKILL.")
    var kill = false

    func run() async throws {
        let id = job.id
        // A take runs no command: it is taken back, and nothing under its owner is signalled
        if let take = Store.readState().jobs.first(where: { $0.id == id && $0.isTake }) {
            do { try Control.cancel(id, by: "xq cancel") } catch { fail("\(error)", code: 1) }
            say("took back #\(id) \(take.label)")
            return
        }
        let j: Job
        do { j = try Control.ownedJob(id) } catch { fail("\(error)", code: 1) }
        if kill {
            let pids = await ProcTable.current().descendants(of: j.wrapperPid).reversed().map(\.pid)
            for p in pids { Darwin.kill(p, SIGKILL) }
            say("killed the command of #\(id)")
            Log.queue.notice("""
                xq cancel --kill #\(id, privacy: .public) \(j.label, privacy: .public): \
                sent SIGKILL to pids \(pids.map(String.init).joined(separator: " "), privacy: .public)
                """)
        } else {
            do { try Control.cancel(id, by: "xq cancel") } catch { fail("\(error)", code: 1) }
            say("asked #\(id) \(j.label) to stop")
        }
    }
}

/// Change a waiting job and say what changed, with its place in the queue (as the MCP tools say it)
func steer(_ change: () throws -> Job, _ text: (Job) -> String) {
    let job: Job
    do { job = try change() } catch { fail("\(error)", code: 1) }
    say(text(job) + placeText(job.id, in: Store.readState()))
}

struct FrontCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "front", abstract: "Move a waiting job to the front of the queue (running jobs are not stopped).")

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    func run() throws {
        steer({ try Control.front(job.id, by: "xq front") }) { "moved #\($0.id) \($0.label) to the front of the queue" }
    }
}

struct AdmitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "admit",
        abstract: "Let a waiting job start without the room check (the policy, maxSlots, ramp-up and the machine).",
        discussion: """
            It still waits for its turn in the queue, for a job with the same DerivedData and for --solo. It is \
            refused while one of the job's simulators is lent to someone else. It replaces a hold. Under the agent policy, every job beyond slots waits for this \
            (or for the MCP tool admit). Undo it with xq release. The number of a wait to borrow a simulator (xq sim \
            take) lets it boot the simulator without the room check.
            """)

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    @Option(help: "Why (shown in xq status).")
    var reason: String?

    func run() throws {
        if Store.readState().simWaits.contains(where: { $0.id == job.id }) {
            do {
                let w = try Control.admitSim(job.id, reason: reason, by: "xq admit")
                let p = Lending.place(of: w, in: Store.readState())
                say("admitted #\(w.id) \(w.label): it boots \(w.name) without the room check when its turn comes (place \(p.place) of \(p.of))")
            } catch {
                fail("\(error)", code: 1)
            }
            return
        }
        steer({ try Control.admit(job.id, reason: reason, by: "xq admit") }) {
            "admitted #\($0.id) \($0.label): it starts when its turn comes, without the room check"
        }
    }
}

struct HoldCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hold",
        abstract: "Keep a waiting job waiting, with a reason, until xq admit or xq release.",
        discussion: "It keeps its place in the queue, so the jobs behind it wait too. Use xq front to let another go first.")

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    @Option(help: "Why it waits (shown in xq status, the menu bar and the waiting xq run).")
    var reason: String

    func run() throws {
        steer({ try Control.hold(job.id, reason: reason, by: "xq hold") }) { "held #\($0.id) \($0.label): \(reason)" }
    }
}

struct ReleaseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release", abstract: "Clear the admit or hold of a waiting job, so the policy decides again.")

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    func run() throws {
        steer({ try Control.release(job.id, by: "xq release") }) { "released #\($0.id) \($0.label): the policy decides again" }
    }
}

// MARK: - history / xcode

struct HistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "history", abstract: "Show finished jobs.")

    @Argument(help: "How many to show.")
    var count = 20

    @Flag(help: "Write them as one JSON object (the same shape as recent jobs in xq status --json).")
    var json = false

    func run() throws {
        if json { return output(jsonText(HistoryReport(Store.readState(), count: count))) }
        let h = Store.readState().history.suffix(count)
        for d in h { output(Format.historyLine(d)) }
        if h.isEmpty { say("no history yet") }
    }
}

struct XcodeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcode", abstract: "Show which Xcode xq would use and why, and the installed Xcodes.")

    @Option(help: "An Xcode .app path or a version such as 26.2.")
    var xcode: String?

    func run() async throws {
        do {
            let x = try await Xcodes.resolve(explicit: xcode)
            output("using: \(x.short)  \(x.build)  \(x.app)  (from \(x.source))")
        } catch {
            say("\(error)")
        }
        let all = await Xcodes.installed()
        output("installed:" + (all.isEmpty ? " none" : ""))
        for x in all { output("  \(x.short)  \(x.build)  \(x.app)") }
    }
}

struct GuideCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "guide",
        abstract: "How to work through xq: a guide for coding agents (and people), in Markdown.",
        discussion: "The MCP tool guide returns the same text. Point your agent at it, for example in AGENTS.md.")

    func run() throws {
        output(AgentGuide.text)
    }
}
