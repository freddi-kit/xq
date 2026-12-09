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
        commandName: "status", abstract: "Show running and waiting jobs, simulators and recent history.", aliases: ["st"])

    func run() async throws {
        output(Format.report(await Snapshot.take()))
    }
}

// MARK: - wait

struct WaitCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Wait until everything (or one job) is done, including xcodebuild running outside xq.")

    @Option(help: "Wait only for this job number.")
    var job: Int?

    @Option(help: "Seconds the queue must stay empty before it counts as idle (covers gaps between devices).")
    var settle: Double = 10

    func run() async throws {
        var last = ""
        var quietSince: Date?
        let start = Date()
        while true {
            let snap = await Snapshot.take(sims: false, policy: false)
            let busy: String?
            if let job {
                busy = snap.state.jobs.first { $0.id == job }.map { "#\($0.id) \($0.label) (\($0.phase == .running ? "running" : "waiting"))" }
            } else if !snap.idle {
                var parts = snap.state.running.map { "#\($0.id) \($0.label)" }
                if !snap.state.waiting.isEmpty { parts.append("\(snap.state.waiting.count) waiting") }
                parts += ProcTable.collapsed(snap.foreign).map { "\($0.displayName) pid \($0.pid) outside xq" }
                busy = parts.joined(separator: ", ")
            } else {
                busy = nil
            }
            if let busy {
                quietSince = nil
                if busy != last { say("waiting — \(busy)"); last = busy }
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
        commandName: "cancel", abstract: "Stop a running job, or withdraw a waiting one.")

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

struct FrontCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "front", abstract: "Move a waiting job to the front of the queue (running jobs are not stopped).")

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    func run() throws {
        do { try Control.front(job.id, by: "xq front") } catch { fail("\(error)", code: 1) }
        say("moved #\(job.id) to the front")
    }
}

struct AdmitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "admit",
        abstract: "Let a waiting job start without the room check (the policy, maxSlots, ramp-up and the machine).",
        discussion: """
            It still waits for its turn in the queue, for a job with the same DerivedData and for --solo. It is \
            refused while one of the job's simulators is lent to someone else. It replaces a hold. Under the agent policy, every job beyond slots waits for this \
            (or for the MCP tool admit). Undo it with xq release.
            """)

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    @Option(help: "Why (shown in xq status).")
    var reason: String?

    func run() throws {
        do { try Control.admit(job.id, reason: reason, by: "xq admit") } catch { fail("\(error)", code: 1) }
        say("admitted #\(job.id): it starts when its turn comes, without the room check")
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
        do { try Control.hold(job.id, reason: reason, by: "xq hold") } catch { fail("\(error)", code: 1) }
        say("held #\(job.id): \(reason)")
    }
}

struct ReleaseCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release", abstract: "Clear the admit or hold of a waiting job, so the policy decides again.")

    @Argument(help: "Job number (see xq status).")
    var job: JobNumber

    func run() throws {
        do { try Control.release(job.id, by: "xq release") } catch { fail("\(error)", code: 1) }
        say("released #\(job.id): the policy decides again")
    }
}

// MARK: - history / xcode

struct HistoryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "history", abstract: "Show finished jobs.")

    @Argument(help: "How many to show.")
    var count = 20

    func run() throws {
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
