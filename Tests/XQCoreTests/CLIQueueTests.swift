import Foundation
import Testing
@testable import XQCore

/// Helpers for the command-line tests of the queue, the config and turns: state written in this process, processes
/// that stand in for a shell or an xq run, and xq runs that finish in the background
enum QueueFixture {
    /// A process this test owns that sleeps until stopped: the owner of a turn, a loan or a job in the state
    final class Sleeper: Sendable {
        let process: Background
        var pid: Int32 { process.pid }

        init() async throws {
            let tmp = FileManager.default.temporaryDirectory
            process = try await Background.launch("/bin/sleep", ["60"], env: [:], cwd: tmp, output: tmp)
        }

        func stop() {
            process.stop()
            process.remove()
        }
    }

    /// A process that sleeps until stopped and is not a descendant of the test (its parent has exited), like a shell
    /// in another terminal: the test process is not above it
    final class Stranger: Sendable {
        let pid: Int32

        init() async throws {
            let tmp = FileManager.default.temporaryDirectory
            let sh = try await Background.launch("/bin/sh", ["-c", "/bin/sleep 60 </dev/null >/dev/null 2>&1 & echo $!"],
                                                 env: [:], cwd: tmp, output: tmp)
            defer { sh.remove() }
            await sh.finish(seconds: 30)
            pid = try #require(Int32(sh.out.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        func stop() { kill(pid, SIGTERM) }
    }

    /// An xq that runs in the background, so that the test can change the queue while it waits
    final class Pending: Sendable {
        private let task: Task<CLI.Result, any Error>

        init(_ cli: CLI, _ args: [String], env: [String: String] = [:], cwd: URL? = nil) {
            task = Task { try await cli.run(args, env: env, cwd: cwd) }
        }

        /// Its result once it has finished (cli.run fails the test if it runs past its time limit)
        func finish() async throws -> CLI.Result { try await task.value }
    }

    /// The state of the scratch home, read in this process
    static func state(_ cli: CLI) -> State {
        Store.$home.withValue(cli.home) { Store.readState() }
    }

    /// Changes the state of the scratch home in this process
    static func update(_ cli: CLI, _ body: (inout State) -> Void) throws {
        try Store.$home.withValue(cli.home) { try Store.update(body) }
    }

    /// A project folder in the scratch home (jobs in different folders never wait for the same DerivedData)
    static func folder(_ cli: CLI, _ name: String) throws -> URL {
        let url = cli.home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The path as the process that runs in it sees it (/var is /private/var)
    static func real(_ url: URL) -> String {
        guard let p = realpath(url.path, nil) else { return url.path }
        defer { free(p) }
        return String(cString: p)
    }

    /// The pid of a process that has exited
    static func deadPid() async throws -> Int32 {
        let tmp = FileManager.default.temporaryDirectory
        let p = try await Background.launch("/usr/bin/true", [], env: [:], cwd: tmp, output: tmp)
        defer { p.remove() }
        await p.finish()
        return p.pid
    }

    /// Starts `xq run --label <label> -- sleep 30` in its own folder
    static func job(_ cli: CLI, _ label: String) async throws -> Background {
        try await cli.background(["run", "--label", label, "--", "sleep", "30"], cwd: folder(cli, label))
    }

    /// Waits until the job is in the queue in this phase
    static func until(_ cli: CLI, _ id: Int, is phase: Job.Phase) async throws {
        try await cli.eventually("#\(id) is \(phase)") { state(cli).jobs.contains { $0.id == id && $0.phase == phase } }
    }

    /// A job written straight into the state, as an xq run would queue it
    static func job(_ id: Int, _ label: String, cwd: String, pid: Int32, running: Bool = false, sims: [String] = []) -> Job {
        var j = Job(id: id, label: label, cwd: cwd, argv: ["sleep", "30"], wrapperPid: pid, sims: sims)
        if running {
            j.phase = .running
            j.started = Date()
        }
        return j
    }

    /// A take (no command) written straight into the state
    static func take(_ id: Int, _ label: String, owner: Int32, running: Bool = true, agent: Bool = false,
                     sims: [String] = []) -> Job {
        var j = Job(id: id, label: label, cwd: "/Users/u/\(label)", argv: [], wrapperPid: owner, sims: sims)
        j.agentTake = agent
        if running {
            j.phase = .running
            j.started = Date()
            j.until = Date().addingTimeInterval(3600)
        }
        return j
    }

    static let agentConfig = #"{"watch": ["no-such-process"], "policy": "agent", "slots": 1}"#
    static let iPhone = CLI.fakeSims[0].udid
}

/// The commands that show and steer the queue, run as a person runs them: status, history, wait, cancel, front,
/// admit, hold, release, and the top-level command itself
@Suite(.serialized) struct CLIQueueTests {
    typealias F = QueueFixture

    // MARK: xq itself

    @Test func versionHelpGuideAndUnknownCommands() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let version = try await cli.run(["--version"])
        #expect(version.status == 0)
        #expect(version.out == XQVersion.current + "\n")

        let help = try await cli.run(["--help"])
        #expect(help.status == 0)
        #expect(help.out.hasPrefix("OVERVIEW: Queue xcodebuild and other heavy commands"))
        #expect(help.out.contains("XQ_POLICY and XQ_CONFIG"))

        let guide = try await cli.run(["guide"])
        #expect(guide.status == 0)
        #expect(guide.out == AgentGuide.text + "\n")

        let unknown = try await cli.run(["no-such-command"])
        #expect(unknown.status == 64)
        #expect(unknown.err.contains("no-such-command"))
        #expect(unknown.out.isEmpty)
    }

    /// Any command writes the default config when there is none
    @Test func writesTheDefaultConfigWhenMissing() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let config = cli.home.appendingPathComponent("config.json")
        try FileManager.default.removeItem(at: config)
        #expect(try await cli.run(["--version"]).status == 0)
        let data = try Data(contentsOf: config)
        #expect(try JSONDecoder().decode(Config.self, from: data) == Config())
    }

    // MARK: status and history

    @Test func statusOfAnEmptyQueue() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        for args in [["status"], ["st"]] {
            let r = try await cli.run(args)
            #expect(r.status == 0)
            #expect(r.out.hasPrefix("Machine: "))
            #expect(r.out.contains("\nRunning: none\n"))
            #expect(r.out.contains("\nWaiting: none"))
            #expect(!r.out.contains("Recent:"))
            // The booted fake iPad is worth showing
            #expect(r.out.contains("Simulators:\n  iPad Pro 11-inch (M5) (iOS 27.0) BBBB1111  booted, free"))
        }
    }

    @Test func statusShowsRunningWaitingAndRecentJobs() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let done = try await cli.run(["run", "--label", "Sketchbook", "--", "/usr/bin/true"], cwd: F.folder(cli, "Sketchbook"))
        #expect(done.status == 0, "\(done.err)")
        let first = try await F.job(cli, "MyApp")
        defer { first.stop() }
        try await F.until(cli, 2, is: .running)
        let second = try await F.job(cli, "Widgets")
        defer { second.stop() }
        try await F.until(cli, 3, is: .waiting)

        let r = try await cli.run(["status"])
        #expect(r.status == 0)
        #expect(r.out.contains("  policy: agent (an agent or a person admits each job, and each simulator to boot for a loan, beyond slots 1)"))
        #expect(r.out.contains("\nRunning: 1\n  #2 MyApp (MyApp)  "))
        #expect(r.out.contains("\n      sleep 30\n"))
        #expect(r.out.contains("\nWaiting: 1\n  #3 Widgets (Widgets)  waiting "))
        #expect(r.out.contains("      why: waiting for an agent to admit it (xq admit 3, or the MCP tool admit)"))
        #expect(r.out.contains("Recent:\n  #1 Sketchbook (Sketchbook)  succeeded  "))

        // --short: one line per item and no command; into a pipe nothing is cut
        let short = try await cli.run(["status", "--short", "--fast"])
        #expect(short.status == 0, "\(short.err)")
        let lines = short.out.split(separator: "\n").map(String.init)
        #expect(lines.count == 3 && lines[0].hasPrefix("Machine: ") && !lines[0].contains("load"))
        #expect(lines[1].hasPrefix("#2  running  ") && lines[1].hasSuffix("  MyApp"))
        #expect(lines[2].hasPrefix("#3  waiting  ") && lines[2].hasSuffix("  Widgets  waits for an admit"))
        #expect(!short.out.contains("sleep 30") && !short.out.contains("Recent:"))
        let both = try await cli.run(["status", "--short", "--json"])
        #expect(both.status == 64 && both.out.isEmpty && both.err.contains("--short and --json do not go together"))
    }

    @Test func history() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let empty = try await cli.run(["history"])
        #expect(empty.status == 0)
        #expect(empty.out.isEmpty)
        #expect(empty.err == "[xq] no history yet\n")

        let dir = try F.folder(cli, "MyApp")
        #expect(try await cli.run(["run", "--label", "MyApp ok", "--", "/usr/bin/true"], cwd: dir).status == 0)
        #expect(try await cli.run(["run", "--label", "MyApp broken", "--", "/usr/bin/false"], cwd: dir).status == 1)

        let all = try await cli.run(["history"])
        #expect(all.status == 0)
        #expect(all.err.isEmpty)
        let lines = all.out.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("#1  ") == true && lines.first?.contains("  succeeded  ") == true)
        #expect(lines.first?.contains("MyApp ok (MyApp)") == true)
        #expect(lines.last?.hasPrefix("#2  ") == true && lines.last?.contains("  failed (1)  ") == true)
        #expect(lines.last?.contains("MyApp broken (MyApp)") == true)

        let last = try await cli.run(["history", "1"])
        #expect(last.out.split(separator: "\n").map(String.init) == [lines[1]])
    }

    @Test func xcodeSaysWhichXcodeAndListsTheInstalledOnes() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let missing = try await cli.run(["xcode", "--xcode", "/Users/u/NoXcode.app"])
        #expect(missing.status == 0)
        #expect(missing.err.hasPrefix("[xq] no Xcode at --xcode path: /Users/u/NoXcode.app\n"))
        #expect(missing.out.hasPrefix("installed:"))
        #expect(!missing.out.contains("using:"))

        let version = try await cli.run(["xcode", "--xcode", "1.0"])
        #expect(version.err.hasPrefix("[xq] Xcode 1.0 from --xcode is not installed (installed: "))

        // Whatever this Mac has
        let any = try await cli.run(["xcode"])
        #expect(any.status == 0)
        #expect(any.out.contains("installed:"))
    }

    // MARK: wait

    @Test func waitOnAnEmptyQueueEndsAtOnce() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let r = try await cli.run(["wait", "--settle", "0"])
        #expect(r.status == 0)
        #expect(r.out.isEmpty)
        #expect(r.err == "[xq] free (waited 0 sec)\n")

        // A number that names nothing is done already
        let none = try await cli.run(["wait", "#42"])
        #expect(none.status == 0)
        #expect(none.err == "[xq] free (waited 0 sec)\n")
    }

    @Test func waitSaysWhatItWaitsForUntilItEnds() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let first = try await F.job(cli, "MyApp")
        defer { first.stop() }
        try await F.until(cli, 1, is: .running)
        let second = try await F.job(cli, "Widgets")
        defer { second.stop() }
        try await F.until(cli, 2, is: .waiting)
        let owner = try await F.Sleeper()
        defer { owner.stop() }
        // A loan of someone else's
        try F.update(cli) { s in
            s.leases.append(Lease(udid: F.iPhone, name: "iPhone 17e", label: "Sketchbook", ownerPid: owner.pid, id: 3))
            s.nextId = 4
        }

        let queue = try await cli.background(["wait", "--settle", "0"])
        let running = try await cli.background(["wait", "1"])
        let job = try await cli.background(["wait", "2"])
        let loan = try await cli.background(["wait", "3"])
        defer { for b in [queue, running, job, loan] { b.stop() } }
        // Each has said what it waits for before anything ends (a fixed pause was too short on a slow CI runner)
        try await cli.eventually("every wait has said what it waits for") {
            [queue, running, job, loan].allSatisfy { $0.err.contains("[xq] waiting: ") }
        }
        second.stop()
        first.stop()
        try F.update(cli) { $0.leases.removeAll() }

        #expect(await queue.finish() == 0)
        #expect(queue.err.hasPrefix("[xq] waiting: #1 MyApp, 1 job waiting\n"))
        #expect(queue.err.contains("[xq] free (waited "))
        #expect(await running.finish() == 0)
        #expect(running.err.hasPrefix("[xq] waiting: #1 MyApp (running)\n"))
        #expect(await job.finish() == 0)
        #expect(job.err.hasPrefix("[xq] waiting: #2 Widgets (waiting)\n"))
        #expect(job.err.contains("[xq] free (waited "))
        #expect(await loan.finish() == 0)
        #expect(loan.err.hasPrefix("[xq] waiting: #3 Sketchbook (has iPhone 17e)\n"))
    }

    /// Inside a job, waiting for it (or for the whole queue, which waits for it) would never end
    @Test func waitRefusesToWaitForItsOwnJob() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let job = try await F.job(cli, "MyApp")
        defer { job.stop() }
        try await F.until(cli, 1, is: .running)

        let queue = try await cli.run(["wait"], env: ["XQ_JOB_ID": "1"])
        #expect(queue.status == 1)
        #expect(queue.err == "[xq] inside #1 MyApp: waiting for the queue to empty would wait for this job too, which never "
                + "ends while this runs (give the number of the job to wait for: xq wait <number>)\n")
        let itself = try await cli.run(["wait", "1"], env: ["XQ_JOB_ID": "1"])
        #expect(itself.status == 1)
        #expect(itself.err == "[xq] inside #1 MyApp: waiting for it would wait for this job too, which never ends while this runs\n")
    }

    /// A job queued behind this shell's own job, waiting only for the slot that job holds
    @Test func waitRefusesToWaitForAJobBehindItsOwn() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "maxSlots": 1}"#)
        defer { cli.remove() }
        let first = try await F.Sleeper()
        defer { first.stop() }
        let second = try await F.Sleeper()
        defer { second.stop() }
        try F.update(cli) { s in
            s.jobs = [F.job(1, "MyApp", cwd: "/Users/u/MyApp", pid: first.pid, running: true),
                      F.job(2, "Widgets", cwd: "/Users/u/Widgets", pid: second.pid)]
            s.nextId = 3
        }
        let r = try await cli.run(["wait", "2"], env: ["XQ_JOB_ID": "1"])
        #expect(r.status == 1)
        #expect(r.err == "[xq] #2 waits for #1 MyApp, which this shell runs inside: waiting for it would never end while this runs\n")
    }

    /// A turn held by this shell (the test process) holds whatever runs under it
    @Test func waitRefusesToWaitForTheTurnItRunsInside() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        try F.update(cli) { s in
            s.jobs = [F.take(1, "MyApp in Xcode", owner: getpid())]
            s.nextId = 2
        }
        let r = try await cli.run(["wait"])
        #expect(r.status == 1)
        #expect(r.err.hasPrefix("[xq] inside #1 MyApp in Xcode: waiting for the queue to empty would wait for this turn too"))
    }

    /// A loan of this shell's, and a job that waits for it
    @Test func waitRefusesToWaitForItsOwnLoan() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let wrapper = try await F.Sleeper()
        defer { wrapper.stop() }
        try F.update(cli) { s in
            s.leases = [Lease(udid: F.iPhone, name: "iPhone 17e", label: "Sketchbook", ownerPid: getpid(), id: 1, taker: getpid())]
            s.jobs = [F.job(2, "Widgets", cwd: "/Users/u/Widgets", pid: wrapper.pid, sims: [F.iPhone])]
            s.nextId = 3
        }
        let loan = try await cli.run(["wait", "1"])
        #expect(loan.status == 1)
        #expect(loan.err == "[xq] #1 Sketchbook is yours (this shell's, or named by XQ_JOB_ID): waiting for it would never end "
                + "(return it with xq sim give 1)\n")
        let job = try await cli.run(["wait", "2"])
        #expect(job.status == 1)
        #expect(job.err == "[xq] #2 waits for a simulator loan this shell holds: waiting for it would never end while this runs\n")
    }

    /// An agent's turn above this shell: it may be this one's, so waiting for the queue or for it is refused
    @Test func waitRefusesToWaitForAnAgentsTurnAboveIt() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        try F.update(cli) { s in
            s.jobs = [F.take(1, "agent work", owner: getpid(), agent: true)]
            s.nextId = 2
        }
        let queue = try await cli.run(["wait"])
        #expect(queue.status == 1)
        #expect(queue.err == "[xq] #1 agent work is an agent's turn held above this shell, and the queue waits until it is "
                + "given back. If it is yours, give it back first (the MCP tool give); otherwise wait for one job: xq wait <number>\n")
        let turn = try await cli.run(["wait", "1"])
        #expect(turn.status == 1)
        #expect(turn.err.hasPrefix("[xq] #1 agent work is an agent's turn held above this shell, and it is held until it is given back."))
    }

    // MARK: cancel

    @Test func cancelStopsARunningJob() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let job = try await F.job(cli, "MyApp")
        defer { job.stop() }
        try await F.until(cli, 1, is: .running)
        // The command must have started before the signal is forwarded to it
        try await cli.eventually("the command runs") { F.state(cli).jobs.first?.childPid != nil }

        let r = try await cli.run(["cancel", "#1"])
        #expect(r.status == 0)
        #expect(r.err == "[xq] asked #1 MyApp to stop\n")
        #expect(await job.finish() != 0)
        #expect(F.state(cli).jobs.isEmpty)
        #expect(F.state(cli).history.map(\.id) == [1])
    }

    @Test func cancelKillsTheCommandOfAJob() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let job = try await F.job(cli, "MyApp")
        defer { job.stop() }
        try await F.until(cli, 1, is: .running)
        try await cli.eventually("the command runs") { F.state(cli).jobs.first?.childPid != nil }

        let r = try await cli.run(["cancel", "1", "--kill"])
        #expect(r.status == 0)
        #expect(r.err == "[xq] killed the command of #1\n")
        #expect(await job.finish() == 128 + SIGKILL)
        #expect(F.state(cli).jobs.isEmpty)
    }

    /// A waiting xq run withdraws its job when it is cancelled
    @Test func cancelWithdrawsAWaitingJob() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let first = try await F.job(cli, "MyApp")
        defer { first.stop() }
        try await F.until(cli, 1, is: .running)
        let second = try await F.job(cli, "Widgets")
        defer { second.stop() }
        try await F.until(cli, 2, is: .waiting)

        let r = try await cli.run(["cancel", "2"])
        #expect(r.status == 0)
        #expect(r.err == "[xq] asked #2 Widgets to stop\n")
        #expect(await second.finish() == 128 + SIGTERM)
        #expect(F.state(cli).jobs.map(\.id) == [1])
        #expect(F.state(cli).history.last.map { $0.id == 2 && $0.status == nil } == true)
    }

    @Test func cancelTakesBackATurn() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let owner = try await F.Sleeper()
        defer { owner.stop() }
        try F.update(cli) { s in
            s.jobs = [F.take(1, "MyApp in Xcode", owner: owner.pid)]
            s.nextId = 2
        }
        let r = try await cli.run(["cancel", "1"])
        #expect(r.status == 0)
        #expect(r.err == "[xq] took back #1 MyApp in Xcode\n")
        #expect(F.state(cli).jobs.isEmpty)
        #expect(owner.process.isRunning, "nothing is signalled")
    }

    @Test func cancelExplainsNumbersThatAreNotJobs() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let missing = try await cli.run(["cancel", "99"])
        #expect(missing.status == 1)
        #expect(missing.err == "[xq] #99 is not in the queue (see xq status)\n")

        let bad = try await cli.run(["cancel", "MyApp"])
        #expect(bad.status == 64)

        #expect(try await cli.run(["run", "--label", "MyApp", "--", "/usr/bin/true"]).status == 0)
        let ended = try await cli.run(["cancel", "1"])
        #expect(ended.status == 1)
        #expect(ended.err == "[xq] #1 MyApp has already ended: succeeded (see xq history)\n")

        let owner = try await F.Sleeper()
        defer { owner.stop() }
        try F.update(cli) { s in
            s.leases = [Lease(udid: F.iPhone, name: "iPhone 17e", label: "Sketchbook", ownerPid: owner.pid, id: 2)]
            s.nextId = 3
        }
        let loan = try await cli.run(["cancel", "2"])
        #expect(loan.status == 1)
        #expect(loan.err == "[xq] #2 is the loan of the simulator iPhone 17e to Sketchbook, not a job "
                + "(return it with xq sim give 2 or sim_give)\n")
    }

    /// A job whose xq run is gone is removed, and nothing is signalled
    @Test func cancelRemovesAJobWhoseXqRunIsGone() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let dead = try await F.deadPid()
        try F.update(cli) { s in
            s.jobs = [F.job(1, "MyApp", cwd: "/Users/u/MyApp", pid: dead, running: true)]
            s.nextId = 2
        }
        for args in [["cancel", "1"], ["cancel", "1", "--kill"]] {
            if F.state(cli).jobs.isEmpty {
                try F.update(cli) { $0.jobs = [F.job(1, "MyApp", cwd: "/Users/u/MyApp", pid: dead, running: true)] }
            }
            let r = try await cli.run(args)
            #expect(r.status == 1)
            #expect(r.err == "[xq] #1 MyApp: its xq run (pid \(dead)) is gone. Nothing was signalled; the job was removed from the queue.\n")
            #expect(F.state(cli).jobs.isEmpty)
            #expect(F.state(cli).history.last?.status == -1)
        }
    }

    // MARK: front, admit, hold, release

    @Test func steerWaitingJobs() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let first = try await F.job(cli, "MyApp")
        defer { first.stop() }
        try await F.until(cli, 1, is: .running)
        let second = try await F.job(cli, "Widgets")
        defer { second.stop() }
        try await F.until(cli, 2, is: .waiting)
        let third = try await F.job(cli, "Sketchbook")
        defer { third.stop() }
        try await F.until(cli, 3, is: .waiting)

        let front = try await cli.run(["front", "3"])
        #expect(front.status == 0)
        #expect(front.err == "[xq] moved #3 Sketchbook to the front of the queue (place 1 of 2)\n")
        #expect(F.state(cli).waiting.map(\.id) == [3, 2])

        let hold = try await cli.run(["hold", "2", "--reason", "after the release build"])
        #expect(hold.status == 0)
        #expect(hold.err == "[xq] held #2 Widgets: after the release build (place 2 of 2)\n")
        #expect(F.state(cli).jobs.first { $0.id == 2 }?.decision?.by == "xq hold")

        let blank = try await cli.run(["hold", "2", "--reason", "  "])
        #expect(blank.status == 1)
        #expect(blank.err == "[xq] give a reason for the hold (it is shown to whoever waits)\n")

        let release = try await cli.run(["release", "2"])
        #expect(release.status == 0)
        #expect(release.err == "[xq] released #2 Widgets: the policy decides again (place 2 of 2)\n")
        #expect(F.state(cli).jobs.first { $0.id == 2 }?.decision == nil)

        let again = try await cli.run(["release", "2"])
        #expect(again.status == 1)
        #expect(again.err == "[xq] #2 is neither admitted nor held\n")

        for args in [["front", "1"], ["admit", "1"], ["hold", "1", "--reason", "later"], ["release", "1"]] {
            let running = try await cli.run(args)
            #expect(running.status == 1, "\(args)")
            #expect(running.err == "[xq] #1 is already running\n", "\(args)")
        }
        for args in [["front", "99"], ["admit", "99"], ["hold", "99", "--reason", "later"], ["release", "99"]] {
            let missing = try await cli.run(args)
            #expect(missing.status == 1, "\(args)")
            #expect(missing.err == "[xq] #99 is not in the queue (see xq status)\n", "\(args)")
        }

        let admit = try await cli.run(["admit", "3", "--reason", "a small one"])
        #expect(admit.status == 0)
        #expect(admit.err == "[xq] admitted #3 Sketchbook: it starts when its turn comes, without the room check (place 1 of 2)\n")
        let decision = F.state(cli).jobs.first { $0.id == 3 }?.decision
        #expect(decision?.kind == .admit && decision?.reason == "a small one" && decision?.by == "xq admit")
        try await F.until(cli, 3, is: .running)
        #expect(F.state(cli).jobs.first { $0.id == 3 }?.policy == "agent (admitted)")
    }

    /// Where the state cannot be written, xq says so and stops
    @Test func aStateThatCannotBeWrittenStopsXq() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: cli.home.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.home.path) }
        let r = try await cli.run(["run", "--label", "MyApp", "--", "/usr/bin/true"])
        #expect(r.status == 2)
        #expect(r.err.hasPrefix("[xq] cannot write the state: cannot open lock file: "))
    }

    /// An admit would not start a job whose simulator is lent to someone else, so it is refused
    @Test func admitIsRefusedWhileTheSimulatorIsLent() async throws {
        let cli = try CLI(config: F.agentConfig)
        defer { cli.remove() }
        let owner = try await F.Sleeper()
        defer { owner.stop() }
        let wrapper = try await F.Sleeper()
        defer { wrapper.stop() }
        try F.update(cli) { s in
            s.leases = [Lease(udid: F.iPhone, name: "iPhone 17e", label: "Sketchbook", ownerPid: owner.pid, id: 1)]
            s.jobs = [F.job(2, "Widgets", cwd: "/Users/u/Widgets", pid: wrapper.pid, sims: [F.iPhone])]
            s.nextId = 3
        }
        let r = try await cli.run(["admit", "2"])
        #expect(r.status == 1)
        #expect(r.err == "[xq] #2 Widgets uses iPhone 17e, which is lent to #1 Sketchbook. Admit it once the simulator is free "
                + "(see xq sim list).\n")
        #expect(F.state(cli).jobs.first?.decision == nil)
    }
}
