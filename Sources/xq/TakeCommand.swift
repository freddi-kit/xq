import ArgumentParser
import Foundation
import os
import XQCore

struct TakeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "take",
        abstract: "Wait for a turn and keep it, without a command, until xq give.",
        discussion: """
            For work that xq run cannot wrap: building, testing and running an app in Xcode (by hand, or by an \
            agent through Xcode's MCP tools), or several commands in a row. Waits in the same queue as xq run, then \
            holds a slot, and the --sim simulators (booted), until xq give, until the owner exits (default: the \
            shell that ran xq take), or for --minutes (default: leaseMinutes in the config). Prints the job number.

            While the turn is held, an xq run under the owner starts at once, and an xcodebuild there is not counted \
            again as running outside xq. In a script, pass --owner $$ so the turn ends with the script.

            Examples:
              xq take --label "MyApp in Xcode" --sim "iPhone 17e"
              xq give
            """)

    @Option(name: [.customLong("label"), .customShort("l")], help: "Who takes the turn and why (shown to others; default: \"by hand in <folder>\").")
    var label: String?

    @Option(name: .customLong("sim"), help: "A simulator to borrow with the turn: its name, UDID, or the first characters of its UDID. Repeat for more. \"all\" borrows every one (none is booted).")
    var sims: [String] = []

    @Flag(name: .customLong("no-wait"), help: "Fail at once if the turn cannot start now, instead of waiting.")
    var noWait = false

    @Option(help: "Minutes to keep the turn at most (default: leaseMinutes in the config).")
    var minutes: Int?

    @Option(help: "Keep the turn while this process runs (default: the parent of xq, usually your shell).")
    var owner: Int32?

    @Flag(name: .customLong("no-boot"), help: "Do not boot the simulators.")
    var noBoot = false

    func validate() throws {
        if let minutes, minutes <= 0 { throw ValidationError("--minutes must be more than 0") }
        if let owner, owner <= 1 { throw ValidationError("--owner must be a process id") }
    }

    func run() async throws {
        let config = Store.config()
        let owner = self.owner ?? getppid()
        let minutes = self.minutes ?? config.leaseMinutes
        if Darwin.kill(owner, 0) != 0, errno == ESRCH { fail("no process \(owner) to keep the turn for", code: 1) }
        if let held = Store.readState().running.first(where: { $0.isTake && !$0.agentTake && $0.wrapperPid == owner }) {
            say("#\(held.id) \(held.label) already holds a turn for pid \(owner). Give it back with: xq give \(held.id)")
            output("\(held.id)")
            return
        }
        // Inside a job or a turn, the turn has already come: waiting for another would wait for that one
        let st = Store.readState()
        let procs = st.running.isEmpty && st.leases.isEmpty ? ProcTable([]) : await ProcTable.current()
        let jobId = ProcessInfo.processInfo.environment["XQ_JOB_ID"].flatMap(Int.init)
        if let parent = Turn.inside(getpid(), jobId: jobId, state: st, procs: procs) {
            fail("inside #\(parent.id) \(parent.label), which already has a turn: run the work here without xq take "
                 + "(a new turn would wait for that one)", code: 1)
        }
        var sims: [Sim] = []
        var udids: [String] = []
        var all = false
        if !self.sims.isEmpty {
            sims = await Sims.list()
            (udids, all) = pickSims(self.sims, in: sims, config: config)
        }
        // A simulator lent to this shell or a process above it (xq sim take --owner $$) is used as it is, not
        // borrowed again, which would wait for that loan
        let kept = Turn.withoutLoansAbove(sims.filter { udids.contains($0.udid) }, pid: getpid(), jobId: jobId, state: st, procs: procs)
        udids = kept.sims.map(\.udid)
        let cwd = FileManager.default.currentDirectoryPath
        let lab = label ?? "by hand in \((cwd as NSString).lastPathComponent)"
        let job: Job
        do {
            job = try Turn.enqueue(label: lab, cwd: cwd, sims: udids, waiter: getpid(), allSims: all, loans: kept.loans,
                                   notes: kept.notes)
        } catch { fail("cannot write the state: \(error)") }
        for n in kept.notes { say("#\(job.id) \(lab): \(n.line)") }
        if noWait {
            let hold = Turn.Hold(owner: owner, minutes: minutes)
            let r = try? await Turn.step(job.id, sims: sims.filter { udids.contains($0.udid) }, take: hold)
            if case .waiting(let b)? = r?.result {
                _ = try? Control.cancel(job.id, by: "--no-wait")
                fail("the turn cannot start now: \(b.text)", code: 1)
            }
        }
        // While it waits, a signal withdraws it. Once it starts, the turn belongs to the owner
        let runner = Runner()
        runner.jobId = job.id
        runner.install()
        let waitStart = Date()
        let started = await waitForTurn(id: job.id, label: lab, sims: sims, take: .init(owner: owner, minutes: minutes))
        runner.uninstall()
        let held = noBoot || all ? sims.filter { udids.contains($0.udid) } : await Turn.bootSims(of: started)
        let waited = Int(Date().timeIntervalSince(waitStart))
        say("#\(job.id) \(lab): took the turn for \(minutes) min" + (waited >= 2 ? " (waited \(Format.duration(waited)))" : "")
            + (held.isEmpty ? "" : ", with \(held.map { "\($0.name) \($0.udid)" }.joined(separator: ", "))")
            + ". Give it back with: xq give \(job.id)")
        output("\(job.id)")
    }
}

struct GiveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "give",
        abstract: "Give back a turn (xq take, or the MCP tool take), and its simulators.",
        discussion: """
            Gives back your own turn: one held by this shell or a process above it. Someone else's turn (another \
            shell, an agent, or one still waiting in another terminal) needs --force. A simulator borrowed with xq \
            sim take is given back with xq sim give.
            """)

    @Argument(help: "Job number (default: the turn held by this shell or one of its parents).")
    var job: JobNumber?

    @Flag(help: "Also give back someone else's turn.")
    var force = false

    func run() async throws {
        let id: Int
        if let job {
            id = job.id
            let st = Store.readState()
            if let t = st.jobs.first(where: { $0.id == job.id && $0.isTake }), !force {
                let table = await ProcTable.current()
                let above = Set(table.ancestors(of: getpid()))
                // Running: the owner holds it. Waiting: the process that waits for it (xq take, or an MCP server),
                // which is this shell's when it was started from this shell
                let waitsHere = table.ancestors(of: t.wrapperPid).contains(getppid())
                if !above.contains(t.wrapperPid), !waitsHere, !table.dead(t.wrapperPid) {
                    fail("#\(t.id) \(t.label) is \(t.agentTake ? "an agent's turn" : "someone else's turn") (pid \(t.wrapperPid)), "
                         + "not one held by this shell (use --force to give it back anyway)", code: 1)
                }
            }
        } else {
            let st = Store.readState()
            guard let t = Turn.enclosing(getpid(), state: st, procs: await ProcTable.current()) else {
                let others = st.jobs.filter(\.isTake).map { "#\($0.id) \($0.label)" }
                fail("no turn is held by this shell" + (others.isEmpty ? "" : "; give the job number of one of: " + others.joined(separator: ", ")),
                     code: 1)
            }
            id = t.id
        }
        do {
            let j = try Turn.give(id, by: force ? "xq give --force" : "xq give")
            say("gave back #\(j.id) \(j.label)" + (j.sims.isEmpty ? "" : " and its simulators"))
        } catch {
            fail("\(error)", code: 1)
        }
    }
}
