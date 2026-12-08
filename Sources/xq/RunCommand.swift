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
            An `xq run` inside another job's command runs right away, so it is safe to use inside scripts.

            Examples:
              xq run --label "app tests" --sim "iPhone 17e" -- xcodebuild -scheme App -destination id=$XQ_SIM_UDID test
              xq run -- scripts/uitest.sh "iPad Pro 11-inch (M5)"
            """)

    @Option(name: [.customLong("label"), .customShort("l")], help: "A name for the job (default: from the command).")
    var label: String?

    @Option(name: .customLong("sim"), help: ArgumentHelp(
        "A simulator to borrow for the job, by name or UDID. Repeat for more.",
        discussion: "Booted first if it is shut down (unused simulators are shut down by the menu bar after idleShutdownMinutes)."))
    var sims: [String] = []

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

    @Flag(name: .customLong("no-boot"), help: "Do not boot borrowed simulators that are shut down.")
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

        // an xq run inside a job's command: the turn has already come
        if let parent = env["XQ_JOB_ID"].flatMap(Int.init), Store.readState().running.contains(where: { $0.id == parent }) {
            say("inside #\(parent), running without waiting")
            Log.queue.info("inside #\(parent, privacy: .public), running \(Format.command(argv), privacy: .public) without waiting")
            throw ExitCode(await spawn(argv, env: env, nice: 0, runner: runner))
        }

        // the Xcode to use (if none, ask to install one and stop)
        let xcode: Xcode
        do { xcode = try await Xcodes.resolve(explicit: self.xcode, env: env) } catch { fail("\(error)", code: 3) }

        var sims: [Sim] = []
        var udids: [String] = []
        if !self.sims.isEmpty {
            sims = await Sims.list(xcode: xcode)
            for k in self.sims {
                guard let s = Sims.resolve(k, in: sims) else { fail("no such simulator: \(k) (see xq sim list)") }
                if config.neverUse.contains(s.udid) { fail("\(s.name) (\(s.udid.prefix(8))) is never lent (neverUse in the config)") }
                if !udids.contains(s.udid) { udids.append(s.udid) }
            }
        }
        let lab = label ?? defaultLabel(argv)
        let cwd = FileManager.default.currentDirectoryPath
        let (solo, front, userCores, userGB) = (self.solo, self.front, cores, self.userGB)
        let id = update { s -> Int in
            let id = s.nextId
            s.nextId += 1
            var job = Job(id: id, label: lab, cwd: cwd, argv: argv, wrapperPid: getpid(), sims: udids, xcode: xcode)
            job.solo = solo
            job.userCores = userCores
            job.userGB = userGB
            s.jobs.append(job)
            if front { s.moveToFront(id) }
            return id
        }
        runner.jobId = id
        runner.install()
        Log.queue.info("""
            enqueued #\(id, privacy: .public) \(lab, privacy: .public) in \(cwd, privacy: .public): \
            \(Format.command(argv), privacy: .public) (\(xcode.short, privacy: .public)\
            \(udids.isEmpty ? "" : ", simulators " + udids.joined(separator: ", "), privacy: .public)\
            \(solo ? ", solo" : "", privacy: .public)\(front ? ", front" : "", privacy: .public))
            """)

        let waitStart = Date()
        await waitForTurn(id: id, label: lab, sims: sims)

        // borrowed simulators that are shut down are booted (the menu bar shuts unused ones down)
        if !noBoot, !udids.isEmpty {
            let now = await Sims.list(xcode: xcode)
            for u in udids {
                guard let s = now.first(where: { $0.udid == u }), !s.booted else { continue }
                say("#\(id) \(lab): booting \(s.name)")
                await Sims.boot(u, xcode: xcode)
            }
        }
        let waited = Int(Date().timeIntervalSince(waitStart))
        say("#\(id) \(lab): starting  \(xcode.short)" + (waited >= 2 ? " (waited \(Format.duration(waited)))" : "")
            + (udids.isEmpty ? "" : "  simulators \(udids.map { String($0.prefix(8)) }.joined(separator: ", "))"))

        var childEnv = env
        childEnv["DEVELOPER_DIR"] = xcode.developerDir
        childEnv["XQ_JOB_ID"] = "\(id)"
        if let first = udids.first {
            childEnv["XQ_SIM_UDID"] = first
            childEnv["XQ_SIM_UDIDS"] = udids.joined(separator: ",")
        }
        let started = Date()
        let meter = meterUsage(id: id, udids: udids, runner: runner)
        let status = await spawn(argv, env: childEnv, nice: noNice ? 0 : config.nice, runner: runner) { pid in
            update { s in
                if let i = s.jobs.firstIndex(where: { $0.id == id }) { s.jobs[i].childPid = pid }
            }
        }
        meter.cancel()
        update { Scheduler.finish(id, status: status, in: &$0) }
        say("#\(id) \(lab): done — \(Format.status(status))  \(Format.duration(Int(Date().timeIntervalSince(started))))")
        throw ExitCode(status)
    }

    /// Wait until the job may start, then mark it running and lend its simulators.
    private func waitForTurn(id: Int, label lab: String, sims: [Sim]) async {
        var last = ""
        var lastScan = Date.distantPast
        var policyError = ""
        while true {
            // A waiter that is not at the head cannot start before the ones ahead of it, so it only reads the state and
            // skips ps (several waiters each running ps every 2 s used almost a whole core). It still reads ps every
            // 30 s to clean up dead jobs.
            let st = Store.readState()
            if let me = st.jobs.first(where: { $0.id == id }), let first = st.waiting.first, first.id != id,
               Date().timeIntervalSince(lastScan) < 30 {
                // A hold or an admit of this job is worth telling, too
                let text = Scheduler.Blocker.ahead(first).text + (me.decision.map { "; \($0.text)" } ?? "")
                if text != last {
                    say("#\(id) \(lab): waiting — \(text)")
                    Log.queue.info("#\(id, privacy: .public) waiting: \(text, privacy: .public)")
                    last = text
                }
                try? await Task.sleep(for: .seconds(3))
                continue
            }
            lastScan = Date()
            // CPU time actually used is measured alongside ps, before taking the lock
            async let measuring = Resources.measured()
            let procs = await ProcTable.current()
            let machine = await measuring
            let cfg = Store.config()
            // The policy is asked before taking the lock, so a slow script never blocks anyone else.
            // A job that is admitted or held does not need its answer
            var decision: Policy.Decision?
            if Policy.isCustom(cfg) {
                let pre = Store.readState()
                if let job = pre.jobs.first(where: { $0.id == id }), job.decision == nil {
                    let builtin = Scheduler.builtinRule(for: job, state: pre, procs: procs, config: cfg, resources: machine)
                    let ctx = Policy.context(job: job, state: pre, procs: procs, config: cfg, resources: machine, builtin: builtin)
                    switch await Policy.decide(config: cfg, context: ctx) {
                    case .decided(let d): decision = d
                    case .failed(let why):
                        if why != policyError { say("the policy failed — \(why) (using the built-in rule)") }
                        policyError = why
                    case .builtin: break
                    }
                }
            }
            let policyName = Policy.name(cfg)
            let r: (Scheduler.Blocker?, Bool, Job.Decision?) = update { s in
                Scheduler.tidy(&s, procs: procs)
                guard let job = s.jobs.first(where: { $0.id == id }) else { return (nil, true, nil) }
                if let b = Scheduler.blocker(for: id, state: s, procs: procs, config: cfg, resources: { machine }, policy: decision) {
                    Scheduler.note(b, for: id, in: &s)
                    return (b, false, nil)
                }
                Scheduler.start(id, in: &s, sims: sims)
                if let i = s.jobs.firstIndex(where: { $0.id == id }) {
                    s.jobs[i].policy = policyName + (job.admitted ? " (admitted)" : "")
                }
                return (nil, false, job.decision)
            }
            if r.1 {
                Log.queue.notice("#\(id, privacy: .public) was removed from the queue while waiting")
                fail("#\(id) was withdrawn", code: 130)
            }
            guard let b = r.0 else {
                // A policy that says "wait" is still overruled while a slot is free
                let how = r.2.map(\.text)
                    ?? decision.map { "the policy said \($0.allow ? "allow" : "wait")" + ($0.reason.isEmpty ? "" : ": \($0.reason)") }
                    ?? "built-in rule"
                Log.queue.notice("started #\(id, privacy: .public) \(lab, privacy: .public) with policy \(policyName, privacy: .public) (\(how, privacy: .public))")
                return
            }
            if b.text != last {
                say("#\(id) \(lab): waiting — \(b.text)")
                Log.queue.info("#\(id, privacy: .public) waiting: \(b.text, privacy: .public)")
                last = b.text
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Every 5 s, measure the CPU and memory used by the command and the simulators it borrowed (for the next estimate).
    private func meterUsage(id: Int, udids: [String], runner: Runner) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let pid = runner.childPid else { continue }
                // also count apps in simulators the script borrowed itself (sim take in uitest.sh and the like)
                let table = await ProcTable.current()
                let me = ProcessInfo.processInfo.processIdentifier
                let sims = Array(Set(udids + Scheduler.simsInUse(by: id, wrapperPid: me, state: Store.readState(), procs: table)))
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
