import ArgumentParser
import Foundation
import os
import XQCore

struct SimCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sim",
        abstract: "List, borrow and return simulators.",
        subcommands: [List.self, Take.self, Give.self, Idle.self, Tidy.self],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "All simulators and who borrowed them.")

        @Flag(help: "Write them as one JSON object (the same shape as simulators in xq status --json).")
        var json = false

        func run() async throws {
            let snap = await Snapshot.take(policy: false)
            // On stderr, so the JSON or the lines on stdout stay as they are
            notOwnList(snap)
            if json { return output(jsonText(SimListReport(snap))) }
            for s in snap.sims { output(Format.simLine(s, in: snap)) }
        }
    }

    struct Take: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Borrow one simulator and print its UDID.",
            discussion: """
                Each simulator has its own line, apart from the queue of jobs: if someone else has it or came first, \
                this waits for it (--no-wait fails instead), and Ctrl-C gets out of line. A job that needs it and \
                came earlier goes first, and so does this before a job that comes later. Boots it if it is shut \
                down. The loan ends with xq sim give, after --minutes (default: leaseMinutes in the config), or when \
                the --owner process exits.

                In a script, borrow with --owner $$: the loan is returned when the script exits, also when it is \
                stopped or killed. Without it, the loan outlives the script until it is given back or its minutes \
                end. (An agent's command tool runs each command in a shell that exits at once, so there a loan never \
                follows the shell by itself: give it back with xq sim give, or pass --owner a process that lives as \
                long as you need it.)
                """)

        @Argument(help: "A simulator: its name, UDID, or the first characters of its UDID.")
        var simulator: String

        @Option(name: [.customLong("label"), .customShort("l")], help: "Who borrows it and why (default: \"by hand in <folder>\").")
        var label: String?

        @Option(help: "Minutes to borrow it for at most (default: leaseMinutes in the config).")
        var minutes: Int?

        @Flag(name: .customLong("no-wait"), help: "Fail at once if it cannot be lent now, instead of waiting.")
        var noWait = false

        @Flag(help: .hidden)
        var wait = false

        @Option(help: ArgumentHelp("Return it when this process exits. Scripts: --owner $$ (default: kept until you give it back or the minutes end).",
                                   valueName: "pid"))
        var owner: Int32?

        @Flag(name: .customLong("no-boot"), help: "Do not boot it.")
        var noBoot = false

        func validate() throws {
            if let minutes, minutes <= 0 { throw ValidationError("--minutes must be more than 0") }
            if let owner, owner <= 1 { throw ValidationError("--owner must be a process id") }
        }

        func run() async throws {
            let minutes = self.minutes ?? Store.config().leaseMinutes
            if let owner, Darwin.kill(owner, 0) != 0, errno == ESRCH { fail("no process \(owner) to keep the simulator for", code: 1) }
            let sims = await Sims.list()
            guard let sim = Sims.resolve(simulator, in: sims) else { fail("no such simulator: \(simulator) (see xq sim list)") }
            let lab = label ?? "by hand in \((FileManager.default.currentDirectoryPath as NSString).lastPathComponent)"
            // Inside a job or a turn that already borrowed it (xq run --sim, xq take --sim), or lent already to this
            // shell or a process above it (xq sim take --owner $$ in a script): used as it is. Waiting for it would
            // wait for a loan that ends only after this does
            let st = Store.readState()
            let procs = st.running.isEmpty && st.leases.isEmpty ? ProcTable([]) : await ProcTable.current()
            let jobId = ProcessInfo.processInfo.environment["XQ_JOB_ID"].flatMap(Int.init)
            let parent = Turn.inside(getpid(), jobId: jobId, state: st, procs: procs)
            if let parent, let l = st.leases.first(where: { $0.udid == sim.udid && $0.jobId == parent.id }) {
                say("#\(parent.id) \(parent.label): " + Job.Note("simHeld", "\(sim.name) is already borrowed by \(l.holder), so it is used as it is").line)
                output(sim.udid)
                return
            }
            if let l = Turn.loansAbove(getpid(), jobId: jobId, state: st, procs: procs).first(where: { $0.udid == sim.udid }) {
                say("\(l.holder): " + Job.Note("simHeld", "\(sim.name) is already yours, so it is used as it is "
                                               + "(it is returned with this loan)").line)
                output(sim.udid)
                return
            }
            if Store.config().neverLends(sim.udid) { fail("\(Sims.PickError.neverLent(sim))", code: 1) }
            // An agent's turn above this shell holds it: entered only with XQ_JOB_ID, as with xq run. Say so, in case
            // that turn is this agent's
            for t in Turn.agentTakes(above: getpid(), state: st, procs: procs) where t.sims.contains(sim.udid) {
                say("#\(t.id) \(t.label) is an agent's turn held above this shell, and it has \(sim.name); this waits for it. "
                    + "If that turn is yours, use it as it is: XQ_JOB_ID=\(t.id) xq sim take \"\(sim.name)\" prints it at once")
            }
            // Inside a job or a turn, the loan is kept while it runs (unless --owner says otherwise), so that nothing
            // is left behind and the job's commands use the simulator as their own
            let owner = self.owner ?? parent.flatMap { $0.agentTake ? nil : $0.wrapperPid }
            func enqueue() -> SimWait {
                do {
                    return try Lending.enqueue(sim, label: lab, minutes: minutes, owner: owner, waiter: getpid(), taker: getppid(),
                                               boots: !noBoot)
                } catch {
                    fail("cannot write the state: \(error)")
                }
            }
            var w = enqueue()
            let runner = Runner()
            runner.jobId = w.id
            let current = Current(w.id)
            // Ctrl-C while it waits, or while the simulator boots: give it up (the loan too, if it was just lent)
            runner.withdraw = { _ = try? Lending.cancel(current.id, by: "Ctrl-C") }
            runner.install()
            var last = ""
            var reminder = AdmitWaits.Reminder()
            let start = Date()
            var lease: Lease?
            while lease == nil {
                let step: Lending.Step
                do {
                    step = try await Lending.look(w.id).step
                } catch {
                    fail("cannot write the state: \(error)")
                }
                switch step {
                case .lent(let l): lease = l
                case .gone:
                    // Given up by xq sim give or the menu (they also send SIGTERM, which may not have come)
                    if Lending.wasWithdrawn(w.id) { fail("withdrew #\(w.id) (given up with xq sim give or the menu)", code: 143) }
                    // Lost: an older xq rewrote the state without the line. Get in line again
                    let old = w.id
                    w = enqueue()
                    current.id = w.id
                    runner.jobId = w.id
                    say("#\(old) lost its place in the line for \(sim.name) (an older xq rewrote the state); waiting again as #\(w.id)")
                    last = ""
                case .waiting, .room:
                    let why = step.why?.text ?? ""
                    if noWait {
                        _ = try? Lending.cancel(w.id, by: "--no-wait")
                        fail("\(sim.name) cannot be lent now: \(why)", code: 1)
                    }
                    if why != last {
                        let place = Lending.place(of: w, in: Store.readState())
                        say("#\(w.id) \(lab): waiting for \(sim.name) (place \(place.place) of \(place.of)): \(why)")
                        last = why
                    }
                    // While booting it waits for an admit, say so again every few minutes
                    let forAdmit = if case .room(.awaitingAgent) = step { true } else { false }
                    if let line = reminder.look(waits: forAdmit, id: w.id, label: lab) { say(line) }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            if !noBoot, await Sims.list().first(where: { $0.udid == sim.udid })?.booted == false {
                say("booting \(sim.name)")
                await Sims.boot(sim.udid, xcode: try? await Xcodes.resolve())
            }
            let waited = Int(Date().timeIntervalSince(start))
            say("#\(w.id) \(lab): borrowed \(sim.name) (\(sim.os)) for \(minutes) min" + (waited >= 2 ? " (waited \(Format.duration(waited)))" : "")
                + ". Return it with: xq sim give \(w.id)")
            // Run from a script without an owner: if the script is stopped, the loan stays for its minutes. Only when
            // the shell above runs a script file, so an agent's one-off shell (zsh -c) and a terminal hear nothing
            if owner == nil, let script = ProcTable.arguments(of: getppid()).flatMap(Proc.shellScript) {
                say("#\(w.id) \(lab): " + Job.Note("noOwner", """
                    borrowed without --owner from the script \((script as NSString).lastPathComponent), so the loan \
                    stays if the script stops before xq sim give \(w.id). To return it when the script exits: \
                    xq sim take --owner $$ ...
                    """).line)
            }
            output(sim.udid)
        }
    }

    struct Give: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Return a borrowed simulator, or withdraw a wait for one.",
            discussion: """
                Gives back your own: a loan with no --owner, or whose owner is this shell or a process above it, and \
                a wait of an xq sim take run from this shell. One that a job borrowed (it is returned when the job \
                ends), or that someone else holds or waits for (an agent, another script), needs --force. A number \
                whose loan or wait has already ended is not an error: it says when and how it ended (given back, \
                its owner exited, ran out after its minutes) and exits 0.
                """)

        @Argument(help: "The number xq sim take printed (#13), or the simulator's name, UDID, or the first characters of its UDID.")
        var simulator: String

        @Flag(help: "Also give back one that a job or someone else has, or a wait of someone else.")
        var force = false

        func run() async throws {
            let table = await ProcTable.current()
            // Loans that have already ended (their owner exited, their minutes ran out) are cleaned up first, so that
            // giving one back says how it ended
            _ = try? Store.update { Scheduler.tidy(&$0, procs: table) }
            let above = Set(table.ancestors(of: getpid()))
            let mine = { (pid: Int32?) in pid.map { above.contains($0) || table.dead($0) } ?? true }
            do {
                let given = try Control.giveSim(simulator, force: force, mine: { mine($0.ownerPid) },
                                                mineWait: { w in table.ancestors(of: w.waiter).contains(getppid()) },
                                                by: force ? "xq sim give --force" : "xq sim give")
                say(given.text)
            } catch let r as Control.GiveRefusal {
                switch r {
                case .notBorrowed: fail("\(r) (see xq sim list)", code: 1)
                case .byJob, .someoneElse: fail("\(r) (use --force to give it back anyway)", code: 1)
                }
            } catch {
                fail("\(error)")
            }
        }
    }

    struct Idle: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Shut down unused simulators now (what the menu bar app does every 15 s while open, every minute while closed).",
            discussion: "Ones not yet unused for idleShutdownMinutes show how long is left.")

        func run() async throws {
            let stopped = await Sims.shutdownIdle(sims: await Sims.list())
            for s in stopped { say("shut down: \(s.name) (\(s.os)) \(s.udid.prefix(8))") }
            let snap = await Snapshot.take(policy: false)
            notOwnList(snap)
            for s in snap.sims where s.booted { output(Format.simLine(s, in: snap)) }
        }
    }

    struct Tidy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "When nothing runs, shut down every booted simulator nobody borrowed (except keepBooted).")

        @Flag(help: "Really shut them down (otherwise only list them).")
        var yes = false

        func run() async throws {
            // What is shut down must rest on a real list and a real process table: no time limit, no kept list
            let snap = await Snapshot.take(policy: false, unlimited: true)
            if !snap.idle { fail("jobs are running or waiting, so nothing is shut down (see xq status)", code: 1) }
            let leased = Set(snap.state.leases.map(\.udid))
            let targets = snap.sims.filter { $0.booted && !leased.contains($0.udid) && !snap.config.keepBooted.contains($0.udid) }
            if targets.isEmpty { say("no simulator to shut down"); return }
            let xcode = try? await Xcodes.resolve()
            for t in targets {
                if yes {
                    await Sims.shutdown(t.udid, xcode: xcode)
                    say("shut down: \(t.name) (\(t.os)) \(t.udid.prefix(8))")
                } else {
                    say("would shut down: \(t.name) (\(t.os)) \(t.udid.prefix(8))")
                }
            }
            if !yes { say("listed only. To shut them down: xq sim tidy --yes") }
        }
    }
}

/// Says so (on stderr, so the lines scripts read stay as they are) when the simulators shown are not a list made
/// just now, or when ps gave no answer, so that who uses a simulator outside xq is unknown
func notOwnList(_ snap: Snapshot) {
    if let note = snap.simsNote ?? snap.noSimsText { say("simulators: \(note)") }
    if let note = snap.processesNote { say("processes: \(note)") }
}

/// The number of the wait a signal withdraws (it changes if the wait has to get in line again)
final class Current: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ id: Int) { value = id }
    var id: Int {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
