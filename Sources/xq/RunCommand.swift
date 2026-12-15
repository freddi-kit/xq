import ArgumentParser
import Foundation
import os
import XQCore

struct RunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Wait for a turn, then run a command with nice.",
        usage: RunArguments.usage,
        discussion: """
            Also waits while xcodebuild runs outside xq. Jobs up to `slots` always run; beyond that, the policy \
            decides whether one more fits (xq policy). Jobs that write the same DerivedData (same -derivedDataPath, \
            or the same folder) never run at the same time; two `xcodebuild test-without-building` jobs may. With \
            exclusiveDerivedData set to false in the config, tests (jobs with --sim, `xcodebuild test`) may share one too.

            The command gets DEVELOPER_DIR (the chosen Xcode), XQ_JOB_ID, XQ_SIM_UDID and XQ_SIM_UDIDS. \
            An `xq run` inside another job's command runs right away, so it is safe to use inside scripts. So does \
            one under the shell that holds a turn (xq take), and one started with XQ_JOB_ID set to a turn that is \
            held (an agent's turn taken with the MCP tool take: XQ_JOB_ID=12 xq run -- xcodebuild ...).

            Simulators: a job borrows the simulators it uses, so that no other job or person uses them at the same \
            time. xq reads them from xcodebuild's -destination (id= or name=). When it cannot tell (a script, or \
            tests without -destination), it says so on standard error in a line with "note simUnknown:", and the \
            job borrows none: give them with --sim, or --sim all for a job that may use any simulator.

            Examples:
              xq run --label "app tests" -- xcodebuild -scheme App -destination "platform=iOS Simulator,name=iPhone 17e" test
              xq run --sim "iPad Pro 11-inch (M5)" -- scripts/uitest.sh "iPad Pro 11-inch (M5)"
              xq run --sim all -- scripts/test-every-device.sh
            """)

    @Option(name: [.customLong("label"), .customShort("l")], help: "A name for the job (default: from the command).")
    var label: String?

    @Option(name: .customLong("sim"), help: ArgumentHelp(
        "A simulator to borrow for the job: its name, UDID, or the first characters of its UDID. Repeat for more. \"all\" borrows every one.",
        discussion: """
            Without --sim, the simulators that xcodebuild's -destination names (id= or name=) are borrowed. Booted \
            first if shut down (unused simulators are shut down by the menu bar after idleShutdownMinutes), except \
            with all.
            """))
    var sims: [String] = []

    @Flag(name: .customLong("no-auto-sim"), help: "Do not borrow the simulators xq finds the command using (from -destination, or while it runs), and do not note it when xq cannot tell.")
    var noAutoSim = false

    @Option(help: "An Xcode .app path or version (default: XQ_XCODE, DEVELOPER_DIR, xcode-select, then the newest installed).")
    var xcode: String?

    @Flag(help: "Jump to the front of the waiting jobs (running jobs are not stopped).")
    var front = false

    @Flag(help: "Run alone (archives and other heavy jobs).")
    var solo = false

    @Option(help: "Estimated CPU cores this job uses (overrides the learned estimate).")
    var cores: Double?

    @Option(help: "Estimated memory in GB this job uses, simulators included (\"8\" or \"8GB\").")
    var mem: String?

    @Flag(name: .customLong("no-nice"), help: "Do not lower the command's priority.")
    var noNice = false

    @Flag(name: .customLong("no-boot"), help: "Do not boot borrowed simulators, or loans used as they are, that are shut down.")
    var noBoot = false

    @Argument(parsing: .captureForPassthrough, help: "The command to run (after --).")
    var command: [String] = []

    func validate() throws {
        switch RunArguments.parse(command) {
        case .command: break
        case .help: throw CleanExit.helpRequest(Self.self)
        case .unknownOption(let o): throw ValidationError("unknown option \(o) before the command (\(RunArguments.usage))")
        case .missing: throw ValidationError("no command to run (\(RunArguments.usage))")
        }
        if let cores, cores <= 0 { throw ValidationError("--cores must be a positive number") }
        if mem != nil, userGB == nil { throw ValidationError("--mem must be a number of GB: \(mem ?? "")") }
    }

    /// the command, without a leading "--"
    var argv: [String] {
        if case .command(let c) = RunArguments.parse(command) { return c }
        return []
    }

    var userGB: Double? {
        guard let mem, let d = Double(mem.replacingOccurrences(of: "GB", with: "", options: .caseInsensitive)), d > 0 else { return nil }
        return d
    }

    func run() async throws {
        let argv = self.argv
        let env = ProcessInfo.processInfo.environment
        let config = Store.config()
        let runner = Runner()

        // an xq run inside a job's command (XQ_JOB_ID names it, or its xq run is above this one, in case a script
        // cleared the environment): the turn has already come. One inside a take is handled below
        let jobId = env["XQ_JOB_ID"].flatMap(Int.init)
        let first = Store.readState()
        let firstTable = first.running.isEmpty ? ProcTable([]) : await ProcTable.current()
        if let parent = Turn.inside(getpid(), jobId: jobId, state: first, procs: firstTable), !parent.isTake {
            // The simulators it uses run as the job's: say whether the job borrowed them, as inside a take
            let asked = self.sims.contains { $0.lowercased() == "all" } ? [] : self.sims
            if !asked.isEmpty || (!noAutoSim && !Destinations.specs(argv).isEmpty) {
                let all = await Sims.list()
                let used = asked.isEmpty ? Destinations.find(argv, in: all).sims : asked.compactMap { Sims.resolve($0, in: all) }
                let loans = Turn.loansAbove(getpid(), jobId: jobId, state: first, procs: firstTable)
                for s in used {
                    let note: Job.Note = if parent.sims.contains(s.udid) {
                        .init("simHeld", "\(s.name) is already borrowed by this job, so the command uses it as it is")
                    } else if let l = loans.first(where: { $0.udid == s.udid }) {
                        .held(l, by: "command")
                    } else {
                        .init("simNotTaken", "\(s.name) is not one of this job's simulators, so it is used without being "
                              + "borrowed (borrow it for the job: xq run --sim \"\(s.name)\")")
                    }
                    say("#\(parent.id) \(parent.label): \(note.line)")
                }
            }
            say("inside #\(parent.id) \(parent.label), running without waiting")
            Log.queue.info("inside #\(parent.id, privacy: .public), running \(Format.command(argv), privacy: .public) without waiting")
            throw ExitCode(await spawn(argv, env: env, nice: 0, runner: runner))
        }

        // the Xcode to use (if none, ask to install one and stop)
        let xcode: Xcode
        do { xcode = try await Xcodes.resolve(explicit: self.xcode, env: env) } catch { fail("\(error)", code: 3) }

        // The simulators to borrow: --sim, every one with --sim all, or else the ones -destination names
        var sims: [Sim] = []
        var udids: [String] = []
        var detected: [Sim] = []
        var notes: [Job.Note] = []
        var all = false
        if !self.sims.isEmpty {
            sims = await Sims.list(xcode: xcode)
            (udids, all) = pickSims(self.sims, in: sims, config: config)
        } else if !noAutoSim {
            if !Destinations.specs(argv).isEmpty { sims = await Sims.list(xcode: xcode) }
            let found = Destinations.find(argv, in: sims)
            for s in found.sims {
                if config.neverLends(s.udid) {
                    notes.append(.init("simNeverLent", "\(s.name) (\(s.udid.prefix(8))) in -destination is never lent (neverUse in the config), so it is not borrowed"))
                    continue
                }
                detected.append(s)
            }
            if let why = found.unsure {
                notes.append(.init("simUnknown", "\(why), so xq cannot tell which simulators it uses and borrows none. If it uses one, run it with "
                                   + "--sim \"<name or UDID>\" (or --sim all); --no-auto-sim hides this note"))
            }
        }
        let lab = label ?? defaultLabel(argv)

        // an xq run inside a take: XQ_JOB_ID names it (an agent's turn from the MCP tool take, which is found no
        // other way), or this shell holds it (xq take). The turn has already come. Its simulators are the take's
        let before = Store.readState()
        let table = before.running.isEmpty && before.leases.isEmpty ? ProcTable([]) : await ProcTable.current()
        let mine = Turn.loansAbove(getpid(), jobId: jobId, state: before, procs: table)
        if let take = Turn.inside(getpid(), jobId: jobId, state: before, procs: table), take.isTake {
            for l in mine where udids.contains(l.udid) || detected.contains(where: { $0.udid == l.udid }) {
                notes.append(.held(l, by: "command"))
            }
            let heldHere = mine.map(\.udid).filter { u in udids.contains(u) || detected.contains { $0.udid == u } }
            udids.removeAll(where: heldHere.contains)
            detected.removeAll { s in mine.contains { $0.udid == s.udid } }
            if let u = udids.first(where: { !take.sims.contains($0) }) {
                let name = sims.first { $0.udid == u }?.name ?? u
                fail("inside #\(take.id) \(take.label), which did not take \(name): give the turn back and take it with that simulator", code: 1)
            }
            for s in detected {
                notes.append(take.sims.contains(s.udid)
                    ? .init("simHeld", "\(s.name) is already borrowed by this turn, so the command uses it as it is")
                    : .init("simNotTaken", "\(s.name) is not one of this turn's simulators, so it is used "
                            + "without being borrowed (take the turn with it: xq take --sim \"\(s.name)\")"))
            }
            for n in notes { say("#\(take.id) \(take.label): \(n.line)") }
            say("inside #\(take.id) \(take.label), running without waiting")
            Log.queue.info("inside #\(take.id, privacy: .public), running \(Format.command(argv), privacy: .public) without waiting")
            var childEnv = env
            childEnv["DEVELOPER_DIR"] = xcode.developerDir
            childEnv["XQ_JOB_ID"] = "\(take.id)"
            let use = udids.isEmpty && heldHere.isEmpty ? take.sims : udids + heldHere
            if let first = use.first {
                childEnv["XQ_SIM_UDID"] = first
                childEnv["XQ_SIM_UDIDS"] = use.joined(separator: ",")
            }
            // Counted as the take's while it runs, so its xcodebuild is not taken for one outside xq. If this
            // process is killed, tidy takes it out
            let me = getpid()
            update { s in
                if let i = s.jobs.firstIndex(where: { $0.id == take.id && $0.phase == .running }), !s.jobs[i].inside.contains(me) {
                    s.jobs[i].inside.append(me)
                }
            }
            let status = await spawn(argv, env: childEnv, nice: noNice ? 0 : config.nice, runner: runner)
            update { s in
                if let i = s.jobs.firstIndex(where: { $0.id == take.id }) { s.jobs[i].inside.removeAll { $0 == me } }
            }
            throw ExitCode(status)
        }
        // An agent's turn above this process is not entered without XQ_JOB_ID: the agent's process may run other
        // agents too. Say so, in case it is this agent's
        for t in Turn.agentTakes(above: getpid(), state: before, procs: table) {
            say("#\(t.id) \(t.label) is an agent's turn held above this shell; this job waits in the queue. "
                + "If that turn is yours, run inside it with XQ_JOB_ID=\(t.id) xq run ...")
        }

        udids += detected.map(\.udid).filter { !udids.contains($0) }
        // A simulator lent to this shell or a process above it (xq sim take --owner $$ in a script, or an agent's
        // sim_take) is this job's already: it is used as it is, not borrowed again, which would wait for that loan
        var asIs: [String] = []
        if before.leases.contains(where: { $0.jobId == nil && udids.contains($0.udid) }) {
            for l in before.leases where l.jobId == nil && udids.contains(l.udid) {
                if mine.contains(l) {
                    asIs.append(l.udid)
                    notes.append(.held(l, by: "job"))
                } else {
                    notes.append(.init("simLent", "\(l.name) is lent to \(l.holder), so the job waits for it. "
                                       + (l.id.map { "If that loan is yours, run inside it (XQ_JOB_ID=\($0) xq run ...) or give it back (xq sim give \($0))" }
                                          ?? "If that loan is yours, give it back (xq sim give \(l.name))")))
                }
            }
            udids.removeAll(where: asIs.contains)
            detected.removeAll { asIs.contains($0.udid) }
        }
        let cwd = FileManager.default.currentDirectoryPath
        let (solo, front, userCores, userGB) = (self.solo, self.front, cores, self.userGB)
        let id = update { s -> Int in
            let id = s.nextId
            s.nextId += 1
            var job = Job(id: id, label: lab, cwd: cwd, argv: argv, wrapperPid: getpid(), sims: udids, xcode: xcode)
            job.solo = solo
            job.userCores = userCores
            job.userGB = userGB
            job.allSims = all
            job.loans = asIs
            job.notes = notes
            s.jobs.append(job)
            if front { s.moveToFront(id) }
            return id
        }
        runner.jobId = id
        runner.install()
        if !detected.isEmpty {
            say("#\(id) \(lab): borrows \(detected.map(\.name).joined(separator: ", ")) from -destination (--no-auto-sim borrows none)")
        }
        for n in notes { say("#\(id) \(lab): \(n.line)") }
        Log.queue.info("""
            enqueued #\(id, privacy: .public) \(lab, privacy: .public) in \(cwd, privacy: .public): \
            \(Format.command(argv), privacy: .public) (\(xcode.short, privacy: .public)\
            \(udids.isEmpty ? "" : ", simulators " + udids.joined(separator: ", "), privacy: .public)\
            \(solo ? ", solo" : "", privacy: .public)\(front ? ", front" : "", privacy: .public))
            """)

        let waitStart = Date()
        _ = await waitForTurn(id: id, label: lab, sims: sims)

        // Borrowed simulators that are shut down are booted (the menu bar shuts unused ones down), and so are the loans
        // used as they are (shut down while the job waited: idleShutdownWhileWaiting). The command starts once they are up
        let boots = (all ? [] : udids) + asIs
        if !noBoot, !boots.isEmpty {
            let now = await Sims.list(xcode: xcode)
            for u in boots {
                guard let s = now.first(where: { $0.udid == u }), !s.booted else { continue }
                say("#\(id) \(lab): booting \(s.name)")
                await Sims.boot(u, xcode: xcode)
            }
        }
        let waited = Int(Date().timeIntervalSince(waitStart))
        say("#\(id) \(lab): starting  \(xcode.short)" + (waited >= 2 ? " (waited \(Format.duration(waited)))" : "")
            + (all ? "  all \(udids.count) simulators" : udids.isEmpty ? "" : "  simulators \(udids.map { String($0.prefix(8)) }.joined(separator: ", "))")
            + "  (stop with: xq cancel \(id))")

        var childEnv = env
        childEnv["DEVELOPER_DIR"] = xcode.developerDir
        childEnv["XQ_JOB_ID"] = "\(id)"
        let use = udids + asIs
        if let first = use.first {
            childEnv["XQ_SIM_UDID"] = first
            childEnv["XQ_SIM_UDIDS"] = use.joined(separator: ",")
        }
        let started = Date()
        let meter = meterUsage(id: id, label: lab, udids: udids, runner: runner, config: config, jobId: jobId)
        let status = await spawn(argv, env: childEnv, nice: noNice ? 0 : config.nice, runner: runner) { pid in
            update { s in
                if let i = s.jobs.firstIndex(where: { $0.id == id }) { s.jobs[i].childPid = pid }
            }
        }
        meter.cancel()
        update { Scheduler.finish(id, status: status, in: &$0) }
        say("#\(id) \(lab): done, \(Format.status(status))  \(Format.duration(Int(Date().timeIntervalSince(started))))")
        throw ExitCode(status)
    }

    /// Every 5 s, measure the CPU and memory used by the command and the simulators it borrowed (for the next
    /// estimate), and look for simulators the command uses that the job did not borrow (LateSims)
    private func meterUsage(id: Int, label lab: String, udids: [String], runner: Runner, config: Config,
                            jobId: Int?) -> Task<Void, Never> {
        Task {
            var simList: (sims: [Sim], at: Date) = ([], .distantPast)
            var handled: Set<String> = []
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let pid = runner.childPid else { continue }
                // also count apps in simulators the script borrowed itself (sim take in uitest.sh and the like)
                let table = await ProcTable.current()
                let me = ProcessInfo.processInfo.processIdentifier
                let below = table.descendants(of: me)
                // The exact arguments of an xcodebuild or simctl under the job (ps loses the spaces in -destination)
                let argvs = below.filter { $0.args.contains("xcodebuild") || $0.args.contains("simctl") }
                    .compactMap { ProcTable.arguments(of: $0.pid) }.filter(LateSims.mayName)
                if !noAutoSim, !argvs.isEmpty {
                    if Date().timeIntervalSince(simList.at) > 60 { simList = (await Sims.list(), Date()) }
                    let found = LateSims.used(argvs, sims: simList.sims).filter { !handled.contains($0.sim.udid) }
                    if !found.isEmpty {
                        let st = Store.readState()
                        // The script's own loans, taken above the job or inside it, are the job's to use as they are
                        let mineAt = Set(below.map(\.pid) + [me])
                        let mine = Set(Turn.loansAbove(me, jobId: jobId, state: st, procs: table).map(\.udid)
                            + st.leases.filter { l in [l.ownerPid, l.taker].contains { $0.map(mineAt.contains) == true } }.map(\.udid))
                        let notes = update { s in LateSims.borrow(found, job: id, mine: mine, config: config, in: &s) }
                        for n in notes { say("#\(id) \(lab): \(n.line)") }
                        handled.formUnion(found.map(\.sim.udid))
                    }
                }
                let held = Store.readState().jobs.first { $0.id == id }?.sims ?? udids
                let sims = Array(Set(held + Scheduler.simsInUse(by: id, roots: [me], state: Store.readState(), procs: table)))
                let u = table.usage(of: pid, sims: sims)
                Log.usage.debug("""
                    #\(id, privacy: .public): \(u.cores, format: .fixed(precision: 2), privacy: .public) cores, \
                    \(u.gb, format: .fixed(precision: 2), privacy: .public) GB (pid \(pid, privacy: .public), \
                    \(sims.count, privacy: .public) simulators)
                    """)
                update { s in
                    guard let i = s.jobs.firstIndex(where: { $0.id == id }) else { return }
                    var m = s.jobs[i].usage ?? Usage()
                    m.add(cores: u.cores, gb: u.gb)
                    s.jobs[i].usage = m
                }
            }
        }
    }
}

/// Wait until the job may start, then mark it running and lend its simulators (xq run, xq take). take: who holds
/// a take once it starts, and for how long. Returns the job as it started
func waitForTurn(id: Int, label lab: String, sims: [Sim], take: Turn.Hold? = nil) async -> Job {
    var last = ""
    // The first waiting line says which command takes the number (simulator loans share the counter)
    var hint = take == nil ? " (stop with: xq cancel \(id))" : " (give back with: xq give \(id))"
    var lastScan = Date.distantPast
    var policyError = ""
    var reminder = AdmitWaits.Reminder()
    let mine = Set(ProcTable.kernelAncestors(of: getpid()))
    while true {
        // A waiter that is not at the head cannot start before the ones ahead of it, so it only reads the state and
        // skips ps (several waiters each running ps every 2 s used almost a whole core). It still reads ps every
        // 30 s to clean up dead jobs.
        let st = Store.readState()
        // A loan of this shell's lets this job pass a head that waits for it (Scheduler.blocker), so then it asks
        // every time
        let passes = st.leases.contains { l in l.jobId == nil && [l.ownerPid, l.taker].contains { $0.map(mine.contains) == true } }
        if let me = st.jobs.first(where: { $0.id == id }), let first = st.waiting.first, first.id != id, !passes,
           Date().timeIntervalSince(lastScan) < 30 {
            // A hold or an admit of this job is worth telling, too
            let text = Scheduler.Blocker.ahead(first).text + (me.decision.map { "; \($0.text)" } ?? "")
            if text != last {
                say("#\(id) \(lab): waiting\(placeText(id, in: st)): \(text)\(hint)")
                hint = ""
                Log.queue.info("#\(id, privacy: .public) waiting: \(text, privacy: .public)")
                last = text
            }
            _ = reminder.look(waits: false, id: id, label: lab)
            try? await Task.sleep(for: .seconds(3))
            continue
        }
        lastScan = Date()
        let r: (result: Turn.Result, policyError: String?)
        do { r = try await Turn.step(id, sims: sims, take: take) } catch { fail("cannot write the state: \(error)") }
        if let why = r.policyError, why != policyError { say("the policy failed: \(why) (using the built-in rule)") }
        policyError = r.policyError ?? ""
        let b: Scheduler.Blocker
        switch r.result {
        case .started(let job): return job
        case .gone:
            Log.queue.notice("#\(id, privacy: .public) was removed from the queue while waiting")
            fail("#\(id) was withdrawn", code: 130)
        case .waiting(let w): b = w
        }
        if b.text != last {
            say("#\(id) \(lab): waiting\(placeText(id, in: Store.readState())): \(b.text)\(hint)")
            hint = ""
            Log.queue.info("#\(id, privacy: .public) waiting: \(b.text, privacy: .public)")
            last = b.text
        }
        // While it waits for an admit, say so again every few minutes
        let forAdmit = if case .awaitingAgent = b { true } else { false }
        if let line = reminder.look(waits: forAdmit, id: id, label: lab) { say(line) }
        try? await Task.sleep(for: .seconds(2))
    }
}

/// The simulators --sim names (xq run, xq take), as UDIDs; fails as the CLI does
func pickSims(_ keys: [String], in sims: [Sim], config: Config) -> (udids: [String], all: Bool) {
    do {
        let p = try Sims.pick(keys, in: sims, config: config)
        return (p.sims.map(\.udid), p.all)
    } catch {
        if case .noSuch = error { fail("\(error) (see xq sim list)") }
        fail("\(error)", code: 1)
    }
}

/// " (place 2 of 3)" for a waiting job, as the MCP tools say it
func placeText(_ id: Int, in s: State) -> String {
    let waiting = s.waiting
    guard let i = waiting.firstIndex(where: { $0.id == id }) else { return "" }
    return " (place \(i + 1) of \(waiting.count))"
}
