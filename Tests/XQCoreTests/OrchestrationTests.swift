import Foundation
import Testing
@testable import XQCore

/// Admits one more job when the machine has room
@Suite struct OrchestrationTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)

    var config: Config {
        var c = Config()
        c.slots = 1
        c.watch = ["xcodebuild"]
        c.jobCores = 4
        c.jobGB = 6
        c.reserveGB = 4
        return c
    }

    func state(_ projects: [String], started: Date? = nil) -> (State, ProcTable) {
        var s = State()
        s.jobs = projects.enumerated().map { i, p in
            Job(id: i + 1, label: p, cwd: "/w/\(p)", argv: ["xcodebuild"], wrapperPid: Int32(100 + i), sims: [])
        }
        let procs = ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") })
        if let started {
            Scheduler.start(1, in: &s, sims: [], now: started)
        }
        return (s, procs)
    }

    @Test func secondJobJoinsWhenTheMachineHasRoom() {
        let now = Date()
        let (s, procs) = state(["myapp", "widgets"], started: now.addingTimeInterval(-200))
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) == nil)
        // Up to the limit of 2
        var s3 = s
        s3.jobs.append(Job(id: 3, label: "x", cwd: "/w/x", argv: ["x"], wrapperPid: 300, sims: []))
        Scheduler.start(2, in: &s3, sims: [], now: now.addingTimeInterval(-200))
        let p3 = ProcTable(procs.procs + [Proc(pid: 300, ppid: 1, args: "xq run")])
        guard case .full(_, _, 2)? = Scheduler.blocker(for: 3, state: s3, procs: p3, config: config, resources: { Self.roomy }, now: now) else {
            Issue.record("went beyond 2 slots")
            return
        }
    }

    @Test func waitsForRampAndForResources() {
        let now = Date()
        let (fresh, procs) = state(["myapp", "widgets"], started: now.addingTimeInterval(-30))
        #expect(Scheduler.blocker(for: 2, state: fresh, procs: procs, config: config, resources: { Self.roomy }, now: now) == .ramp(60))
        let (s, _) = state(["myapp", "widgets"], started: now.addingTimeInterval(-200))
        // The running job's xcodebuild uses 7 cores (load from other apps is ignored)
        let busy = ProcTable(procs.procs + [Proc(pid: 150, ppid: 100, args: "xcodebuild test", cpu: 700)])
        guard case .resources(let why)? = Scheduler.blocker(for: 2, state: s, procs: busy, config: config, resources: { Self.roomy }, now: now) else {
            Issue.record("admitted although the CPU is busy")
            return
        }
        #expect(why.contains("CPU"))
        var low = Self.roomy
        low.availableGB = 9
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { low }, now: now) != nil)
        var hot = Self.roomy
        hot.thermal = 2
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { hot }, now: now) != nil)
        // The first job runs without looking at the machine
        let (empty, p0) = state(["myapp"])
        var loaded = Self.roomy
        loaded.load1 = 50
        #expect(Scheduler.blocker(for: 1, state: empty, procs: p0, config: config, resources: { loaded }, now: now) == nil)
    }

    /// Jobs for the same project (same folder or same DerivedData) never run at the same time
    @Test func sameProjectNeverRunsTwice() {
        let now = Date()
        let (s, procs) = state(["widgets", "widgets"], started: now.addingTimeInterval(-200))
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) == .sameProject(s.jobs[0]))
        // Also waits for an xcodebuild outside xq with the same -derivedDataPath
        var s2 = State()
        s2.jobs = [Job(id: 1, label: "a", cwd: "/w/a", argv: ["xcodebuild", "-derivedDataPath", "/dd/x"], wrapperPid: 100, sims: [])]
        let p2 = ProcTable([Proc(pid: 100, ppid: 1, args: "xq"),
                            Proc(pid: 5, ppid: 1, args: "/X/xcodebuild -derivedDataPath /dd/x test", elapsed: 999)])
        guard case .sameProjectForeign(let p)? = Scheduler.blocker(for: 1, state: s2, procs: p2, config: config, resources: { Self.roomy }, now: now) else {
            Issue.record("did not wait for an outside xcodebuild with the same DerivedData")
            return
        }
        #expect(p.pid == 5)
    }

    /// Tests can run side by side on one DerivedData (only a build needs it to itself)
    @Test func testsShareDerivedData() {
        let now = Date()
        func xb(_ id: Int, _ action: String) -> Job {
            Job(id: id, label: "\(id)", cwd: "/w/widgets", argv: ["xcodebuild", "-derivedDataPath", "/dd/u", action], wrapperPid: Int32(100 + id), sims: [])
        }
        var s = State()
        s.jobs = [xb(1, "test-without-building"), xb(2, "test-without-building")]
        Scheduler.start(1, in: &s, sims: [], now: now.addingTimeInterval(-200))
        let procs = ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") })
        var c = config
        c.policy = "eager"
        let yes = Policy.Decision(allow: true, reason: "")
        func blocker(_ s: State) -> Scheduler.Blocker? {
            Scheduler.blocker(for: 2, state: s, procs: procs, config: c, resources: { Self.roomy }, policy: yes, now: now)
        }
        #expect(blocker(s) == nil)
        #expect(Config().exclusiveDerivedData)
        #expect(try! JSONDecoder().decode(Config.self, from: Data(#"{"exclusiveDerivedData": false}"#.utf8)).exclusiveDerivedData == false)
        // By default (exclusiveDerivedData) other tests wait, since they may build
        s.jobs[1] = xb(2, "test")
        #expect(blocker(s) == .sameProject(s.jobs[0]))
        // With it off, tests share
        c.exclusiveDerivedData = false
        s.jobs[1] = xb(2, "test")
        #expect(blocker(s) == nil)
        // A build in the same DerivedData still waits, and so do tests while a build runs
        s.jobs[1] = xb(2, "build-for-testing")
        #expect(blocker(s) == .sameProject(s.jobs[0]))
        // xcodebuild that builds is a build even with --sim
        s.jobs[1] = xb(2, "build")
        s.jobs[1].sims = ["S2"]
        #expect(blocker(s) == .sameProject(s.jobs[0]))
        // Scripts started in one folder: with --sim they are tests, without it builds
        var scripts = State()
        scripts.jobs = [Job(id: 1, label: "1", cwd: "/w/widgets", argv: ["scripts/uitest.sh", "iPhone 17e"], wrapperPid: 101, sims: ["S1"]),
                        Job(id: 2, label: "2", cwd: "/w/widgets", argv: ["scripts/uitest.sh", "iPad"], wrapperPid: 102, sims: ["S2"])]
        Scheduler.start(1, in: &scripts, sims: [], now: now.addingTimeInterval(-200))
        #expect(blocker(scripts) == nil)
        c.exclusiveDerivedData = true
        #expect(blocker(scripts) == .sameProject(scripts.jobs[0]))
        c.exclusiveDerivedData = false
        scripts.jobs[1].argv = ["scripts/build.sh"]
        scripts.jobs[1].sims = []
        #expect(blocker(scripts) == .sameProject(scripts.jobs[0]))
        #expect(XcodeAction.testsOnly(["/X/xcodebuild", "-scheme", "S", "test-without-building", "-only-testing:T"]))
        #expect(XcodeAction.testsOnly(["xcodebuild", "-scheme", "S", "test"]))
        #expect(!XcodeAction.testsOnly(["xcodebuild", "build", "test-without-building"]))
        #expect(!XcodeAction.testsOnly(["xcodebuild", "clean", "test"]))
        #expect(!XcodeAction.testsOnly(["zsh", "uitest.sh", "test-without-building"]))
        #expect(XcodeAction.readsProductsOnly(["xcodebuild", "test-without-building"]))
        #expect(!XcodeAction.readsProductsOnly(["xcodebuild", "test"]))
        #expect(!XcodeAction.readsProductsOnly(["xcodebuild", "test", "test-without-building"]))
    }

    /// Things outside xq also take a slot (a script and the xcodebuild inside it take one)
    @Test func foreignCountsAsOneSlot() {
        let now = Date()
        let (s, _) = state(["widgets"])
        let procs = ProcTable([
            Proc(pid: 100, ppid: 1, args: "xq run"),
            Proc(pid: 50, ppid: 1, args: "/bin/zsh Tools/uitest.sh", elapsed: 600),
            Proc(pid: 51, ppid: 50, args: "/X/xcodebuild test", elapsed: 500),
        ])
        var c = config
        c.watch = ["xcodebuild", "uitest.sh"]
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now) == nil, "one outside + this job makes 2")
        c.maxSlots = 1
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: c, resources: { Self.roomy }, now: now) != nil)
    }

    @Test func soloRunsAlone() {
        let now = Date()
        let (s0, procs) = state(["myapp", "widgets"], started: now.addingTimeInterval(-200))
        var s = s0
        s.jobs[1].solo = true
        guard case .full? = Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) else {
            Issue.record("a solo job started alongside others")
            return
        }
        let (t0, tp) = state(["myapp", "widgets"], started: now.addingTimeInterval(-200))
        var t = t0
        t.jobs[0].solo = true
        #expect(Scheduler.blocker(for: 2, state: t, procs: tp, config: config, resources: { Self.roomy }, now: now) == .solo(t.jobs[0]))
    }

    func done(_ id: Int, label: String, project: String, cores: Double, gb: Double) -> Done {
        Done(id: id, label: label, project: project, status: 0, started: Date(), ended: Date(), avgCores: cores, peakGB: gb)
    }

    /// Automatic: from machine size without records; otherwise from records (same job, then same project, then all)
    @Test func estimatesFromTheMachineAndTheRecords() throws {
        let c = try JSONDecoder().decode(Config.self, from: Data(#"{"slots":1,"maxSlots":0}"#.utf8))
        #expect(c.maxSlots == nil && c.jobCores == nil, "unset or 0 means automatic")
        let none = Planner.estimate(for: nil, history: [], config: c, resources: Self.roomy)
        #expect(none.cores == 5 && none.gb == 8, "half the cores, one eighth of the memory")
        #expect(Planner.capacity(config: c, resources: Self.roomy, history: []).slots == 2)
        let history = [done(1, label: "MyApp tests", project: "MyApp", cores: 2, gb: 4),
                       done(2, label: "MyApp tests", project: "MyApp", cores: 3, gb: 6),
                       done(3, label: "Widgets build", project: "Widgets", cores: 8, gb: 3)]
        // With a single record, blend 1:2 with machine size (5 cores, 8 GB)
        let one = Planner.estimate(for: nil, history: [done(1, label: "a", project: "p", cores: 2, gb: 2)], config: c, resources: Self.roomy)
        #expect(abs(one.cores - 4) < 1e-9 && abs(one.gb - 6) < 1e-9 && one.source.contains("blended"))
        let job = Job(id: 9, label: "MyApp tests", cwd: "/w/MyApp", argv: ["x"], wrapperPid: 1, sims: [])
        let three = history + [done(4, label: "MyApp tests", project: "MyApp", cores: 4, gb: 5)]
        let same = Planner.estimate(for: job, history: three, config: c, resources: Self.roomy)
        #expect(same.cores == 3 && same.gb == 5 && same.source.contains("same job"))
        var other = job
        other.label = "docs test"
        other.cwd = "/w/Widgets"
        // One record of the same project (8 cores) and the machine (5 cores) at 1:2: 6 cores
        #expect(abs(Planner.estimate(for: other, history: history, config: c, resources: Self.roomy).cores - 6) < 1e-9)
        // Average of all: (2 + 3 + 8) ÷ 3 = 4.33 cores → 10 ÷ 4.33 = 2 jobs. Memory (4 + 6 + 3) ÷ 3 = 4.33 GB
        #expect(Planner.capacity(config: c, resources: Self.roomy, history: history).slots == 2)
        let big = Resources(cores: 24, load1: 0, availableGB: 100, totalGB: 128, thermal: 0)
        #expect(Planner.capacity(config: c, resources: big, history: history).slots == 5)
    }

    /// Given values come first (xq run --cores / --mem, then settings, then automatic)
    @Test func givenValuesComeFirst() throws {
        var c = try JSONDecoder().decode(Config.self, from: Data(#"{"maxSlots":3,"jobCores":2,"reserveGB":10}"#.utf8))
        #expect(Planner.capacity(config: c, resources: Self.roomy, history: []).slots == 3)
        c.maxSlots = nil
        let e = Planner.estimate(for: nil, history: [], config: c, resources: Self.roomy)
        #expect(e.cores == 2 && e.gb == 8 && e.source.contains("config"))
        #expect(Planner.reserve(c, Self.roomy).gb == 10)
        var job = Job(id: 1, label: "a", cwd: "/w/a", argv: ["x"], wrapperPid: 1, sims: [])
        job.userCores = 1
        job.userGB = 2
        let j = Planner.estimate(for: job, history: [], config: c, resources: Self.roomy)
        #expect(j.cores == 1 && j.gb == 2 && j.source.contains("xq run"))
        #expect(Planner.reserve(Config(), Self.roomy).gb == 6.4, "automatic: 10% of the total")
        #expect(Planner.reserve(Config(), Resources(cores: 8, load1: 0, availableGB: 10, totalGB: 16, thermal: 0)).gb == 4, "never below 4 GB")
    }

    /// Measured usage: the command's descendants plus the borrowed simulator's launchd_sim and its descendants
    @Test func measuresTheJobAndItsSimulator() {
        let t = ProcTable([
            Proc(pid: 10, ppid: 1, args: "nice xcodebuild", cpu: 50, rssKB: 1_048_576),
            Proc(pid: 11, ppid: 10, args: "swift-frontend", cpu: 150, rssKB: 1_048_576),
            Proc(pid: 20, ppid: 1, args: "launchd_sim /Users/u/Library/Developer/CoreSimulator/Devices/ABC-1/data/var/run/launchd_bootstrap.plist", cpu: 10, rssKB: 524_288),
            Proc(pid: 21, ppid: 20, args: "SpringBoard", cpu: 90, rssKB: 524_288),
            Proc(pid: 30, ppid: 1, args: "launchd_sim /Devices/OTHER/data", cpu: 400, rssKB: 9_999_999),
        ])
        let u = t.usage(of: 10, sims: ["ABC-1"], footprint: { _ in nil })
        #expect(u.cores == 3 && u.gb == 3, "RSS when footprint cannot be read")
        // Use footprint when readable (shared pages are not counted)
        let f = t.usage(of: 10, sims: ["ABC-1"], footprint: { _ in 512 << 20 })
        #expect(f.gb == 2, "four × 0.5 GB")
        var m = Usage()
        m.add(cores: 2, gb: 1)
        m.add(cores: 4, gb: 3)
        m.add(cores: 3, gb: 2)
        #expect(m.avgCores == 3 && m.peakGB == 3 && m.cores == 3 && m.samples == 3)
    }

    /// A simulator borrowed by a script with sim take --owner $$ also counts toward the xq run jobs inside it
    @Test func simsBorrowedByTheCallingScriptCount() {
        var s = State()
        s.jobs = [Job(id: 1, label: "ui", cwd: "/w/a", argv: ["x"], wrapperPid: 300, sims: [])]
        s.leases = [Lease(udid: "SCRIPT", name: "17e", label: "ui", ownerPid: 200),
                    Lease(udid: "JOB", name: "Duo", label: "#1", jobId: 1),
                    Lease(udid: "OTHER", name: "iPad", label: "other", ownerPid: 999)]
        let procs = ProcTable([Proc(pid: 200, ppid: 1, args: "/bin/zsh tools/uitest.sh"),
                               Proc(pid: 250, ppid: 200, args: "/bin/zsh tools/uitest.sh"),
                               Proc(pid: 300, ppid: 250, args: "xq run"),
                               Proc(pid: 999, ppid: 1, args: "/bin/zsh other.sh")])
        #expect(Scheduler.simsInUse(by: 1, roots: [300], state: s, procs: procs).sorted() == ["JOB", "SCRIPT"])
    }

    @Test func readsTheMachine() {
        let r = Resources.current()
        #expect(r.cores > 0 && r.totalGB > 1 && r.availableGB > 0 && r.availableGB <= r.totalGB)
    }
}

/// Runs external commands with swift-subprocess
@Suite struct ShellTests {
    @Test func runsACommandAndReadsItsOutput() async {
        #expect(await Shell.run("/bin/echo", ["xq"]) == "xq\n")
        // Environment variables can be passed
        #expect(await Shell.run("/usr/bin/printenv", ["XQ_TEST"], env: ["XQ_TEST": "snow"]) == "snow\n")
        // A missing command gives nil
        #expect(await Shell.run("/nowhere/cmd", []) == nil)
        // ps can be read (this process is in it)
        let me = ProcessInfo.processInfo.processIdentifier
        #expect(await ProcTable.current().alive(me))
        // This process's memory can be read
        #expect((Memory.footprint(me) ?? 0) > 0)
    }
}

/// Shuts down unused simulators
@Suite struct IdleSimTests {
    let sims = [Sim(udid: "AAA", name: "17e", runtime: "iOS-27-0", booted: true),
                Sim(udid: "BBB", name: "iPad", runtime: "iOS-27-0", booted: true),
                Sim(udid: "CCC", name: "Duo", runtime: "iOS-27-0", booted: true),
                Sim(udid: "DDD", name: "Max", runtime: "iOS-27-0", booted: false),
                Sim(udid: "EEE", name: "Fold", runtime: "iOS-27-0", booted: true),
                Sim(udid: "FFF", name: "SE", runtime: "iOS-27-0", booted: true),
                Sim(udid: "GGG", name: "Air", runtime: "iOS-27-0", booted: true)]

    @Test func stopsOnlyWhatNobodyUsesAfterTheIdleTime() {
        var c = Config()
        c.idleShutdownMinutes = 10
        c.keepBooted = ["ccc"]
        c.idleShutdownWhileWaiting = false
        var s = State()
        s.leases = [Lease(udid: "AAA", name: "17e", label: "manual")]
        // Planned for a waiting job (kept booted while idleShutdownWhileWaiting is off)
        s.jobs = [Job(id: 1, label: "ui", cwd: "/w", argv: ["x"], wrapperPid: 100, sims: ["EEE"])]
        let procs = ProcTable([
            Proc(pid: 100, ppid: 1, args: "xq run"),
            // System processes inside the simulator (UDID in their path) do not count as using it
            Proc(pid: 20, ppid: 1, args: "launchd_sim /Devices/BBB/data/var/run/launchd_bootstrap.plist"),
            Proc(pid: 21, ppid: 20, args: "/Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/usr/libexec/backboardd"),
            // A running installed app means it is in use (some people run apps without borrowing through xq)
            Proc(pid: 40, ppid: 1, args: "launchd_sim /Devices/GGG/data/var/run/launchd_bootstrap.plist"),
            Proc(pid: 41, ppid: 40, args: "/Users/u/Library/Developer/CoreSimulator/Devices/GGG/data/Containers/Bundle/Application/X/App.app/App"),
            // Anything with the UDID in its arguments, inside or outside xq, is using it
            Proc(pid: 30, ppid: 1, args: "xcrun simctl io FFF recordVideo a.mp4"),
        ])
        let t0 = Date()
        #expect(Scheduler.idleSims(&s, sims: sims, procs: procs, config: c, now: t0).isEmpty, "the first pass only starts counting")
        #expect(Set(s.simIdleSince.keys) == ["BBB"])
        #expect(Scheduler.idleSims(&s, sims: sims, procs: procs, config: c, now: t0.addingTimeInterval(599)).isEmpty)
        #expect(Scheduler.idleSims(&s, sims: sims, procs: procs, config: c, now: t0.addingTimeInterval(600)).map(\.udid) == ["BBB"])
        #expect(s.simIdleSince.isEmpty)
        // Borrowing restarts the count
        var s2 = State()
        _ = Scheduler.idleSims(&s2, sims: sims, procs: procs, config: c, now: t0)
        s2.leases.append(Lease(udid: "BBB", name: "iPad", label: "x"))
        _ = Scheduler.idleSims(&s2, sims: sims, procs: procs, config: c, now: t0.addingTimeInterval(300))
        #expect(s2.simIdleSince["BBB"] == nil)
        // 0 never shuts down
        c.idleShutdownMinutes = 0
        #expect(Scheduler.idleSims(&s, sims: sims, procs: procs, config: c, now: t0.addingTimeInterval(9999)).isEmpty)
    }

    /// With idleShutdownWhileWaiting (the default), a simulator that only a waiting job named counts down too, even
    /// though the waiting xq run and the shell that ran it name it in their arguments. Not once the job runs
    @Test func aSimulatorOnlyAWaitingJobNamedCountsDown() {
        var c = Config()
        c.idleShutdownMinutes = 3
        #expect(c.idleShutdownWhileWaiting)
        let t0 = Date()
        var s = State()
        s.jobs = [Job(id: 1, label: "ui", cwd: "/w", argv: ["x"], wrapperPid: 100, sims: ["EEE"])]
        let procs = ProcTable([Proc(pid: 50, ppid: 1, args: "/bin/zsh -c xq run --sim EEE -- ./uitest.sh", elapsed: 10),
                               Proc(pid: 100, ppid: 50, args: "xq run --sim EEE -- ./uitest.sh", elapsed: 10)], taken: t0)
        let one = [sims[4]]
        _ = Scheduler.idleSims(&s, sims: one, procs: procs, config: c, now: t0)
        #expect(Set(s.simIdleSince.keys) == ["EEE"])
        #expect(Scheduler.idleSims(&s, sims: one, procs: procs, config: c, now: t0.addingTimeInterval(180)).map(\.udid) == ["EEE"])

        // Running, it is the job's
        var running = State()
        running.jobs = s.jobs
        running.jobs[0].phase = .running
        _ = Scheduler.idleSims(&running, sims: one, procs: procs, config: c, now: t0)
        #expect(running.simIdleSince.isEmpty)
        // Off: kept booted
        c.idleShutdownWhileWaiting = false
        var off = State()
        off.jobs = s.jobs
        _ = Scheduler.idleSims(&off, sims: one, procs: procs, config: c, now: t0)
        #expect(off.simIdleSince.isEmpty)
    }

    /// A loan whose holder's job waits in the queue and uses it as it is (Job.loans) counts down: an app the holder
    /// left running before the job came in does not keep it booted, one started while the job waits does, and so does
    /// anything else that names it. Not while a running job uses it, nor while another loan or a job has it
    @Test func aLoanWhoseJobWaitsCountsDown() {
        var c = Config()
        c.idleShutdownMinutes = 3
        let t0 = Date()
        func launchd(_ pid: Int32, of udid: String) -> Proc {
            Proc(pid: pid, ppid: 1, args: "launchd_sim /Devices/\(udid)/data/var/run/launchd_bootstrap.plist")
        }
        func app(_ pid: Int32, under parent: Int32, in udid: String, startedAgo: Int) -> Proc {
            Proc(pid: pid, ppid: parent, args: "/u/Library/Developer/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application/X/App.app/App",
                 elapsed: startedAgo)
        }
        var s = State()
        // Lent an hour ago to the shell 50, whose job came in two minutes ago
        s.leases = [Lease(udid: "AAA", name: "17e", label: "shots", since: t0.addingTimeInterval(-3600), id: 7, taker: 50)]
        var job = Job(id: 8, label: "build", cwd: "/w", argv: ["x"], wrapperPid: 100, sims: [], created: t0.addingTimeInterval(-120))
        job.loans = ["AAA"]
        s.jobs = [job]
        let shell = Proc(pid: 50, ppid: 1, args: "/bin/zsh -c xq run -- xcodebuild -destination id=AAA", elapsed: 3600)
        let run = Proc(pid: 100, ppid: 50, args: "xq run -- xcodebuild -destination id=AAA", elapsed: 120)
        let left = ProcTable([shell, run, launchd(20, of: "AAA"), app(21, under: 20, in: "AAA", startedAgo: 600)], taken: t0)
        let one = [sims[0]]
        _ = Scheduler.idleSims(&s, sims: one, procs: left, config: c, now: t0)
        #expect(Set(s.simIdleSince.keys) == ["AAA"], "the app was left before the job came in")
        #expect(Scheduler.idleSims(&s, sims: one, procs: left, config: c, now: t0.addingTimeInterval(180)).map(\.udid) == ["AAA"])

        // An app started while the job waits, or something else that names it, keeps it booted
        for busy in [app(22, under: 20, in: "AAA", startedAgo: 30),
                     Proc(pid: 30, ppid: 1, args: "xcrun simctl io AAA recordVideo a.mp4", elapsed: 30)] {
            var b = s
            b.simIdleSince = [:]
            _ = Scheduler.idleSims(&b, sims: one, procs: ProcTable([shell, run, launchd(20, of: "AAA"), busy], taken: t0),
                                   config: c, now: t0)
            #expect(b.simIdleSince.isEmpty, "\(busy.args)")
        }
        // A running job that uses it as it is
        var running = s
        running.jobs.append({ var r = Job(id: 9, label: "test", cwd: "/v", argv: ["x"], wrapperPid: 101, sims: [])
                              r.phase = .running; r.loans = ["AAA"]; return r }())
        #expect(Scheduler.waitingHolds(running).isEmpty)
        // A loan that is not the job's (the job named it and waits for it), or a job's own lease
        var other = s
        other.jobs[0].loans = []
        other.jobs[0].sims = ["AAA"]
        #expect(Scheduler.waitingHolds(other).isEmpty)
        var leased = s
        leased.leases[0].jobId = 3
        #expect(Scheduler.waitingHolds(leased).isEmpty)
    }

    /// While xq shuts a simulator down, a job that uses it (named, or as a loan used as it is) waits; then it may start
    @Test func aJobWaitsWhileItsSimulatorShutsDown() {
        let c = Config()
        var s = State()
        var job = Job(id: 8, label: "build", cwd: "/w", argv: ["x"], wrapperPid: 100, sims: ["BBB"])
        job.loans = ["AAA"]
        s.jobs = [job]
        let procs = ProcTable([])
        let loan = Lease(udid: "AAA", name: "17e", label: "shots", id: 7, taker: 50)
        s.leases = [loan]
        #expect(Scheduler.blocker(for: 8, state: s, procs: procs, config: c) == nil, "its own loan is used as it is")
        for u in ["AAA", "BBB"] {
            var down = s
            let l = Lease(udid: u, name: u, label: "xq (idle shutdown)", ownerPid: 1, shutdown: true)
            down.leases.append(l)
            #expect(Scheduler.blocker(for: 8, state: down, procs: procs, config: c) == .simLeased(l), "\(u)")
        }
    }

    /// An app left running by the job that held the simulator does not keep it booted; one started after it was given
    /// back does, and so does one in a simulator xq never lent
    @Test func appsLeftByTheHolderDoNotKeepItBooted() {
        var c = Config()
        c.idleShutdownMinutes = 3
        let t0 = Date()
        // Each simulator's launchd_sim (pid 2x) and the apps under it
        func launchd(_ pid: Int32, of udid: String) -> Proc {
            Proc(pid: pid, ppid: 1, args: "launchd_sim /Devices/\(udid)/data/var/run/launchd_bootstrap.plist")
        }
        func app(_ pid: Int32, under parent: Int32, in udid: String, startedAgo: Int) -> Proc {
            Proc(pid: pid, ppid: parent, args: "/u/Library/Developer/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application/X/App.app/App",
                 elapsed: startedAgo)
        }
        // AAA and BBB were given back a minute ago; CCC was never lent
        let procs = ProcTable([launchd(20, of: "AAA"), launchd(21, of: "BBB"), launchd(22, of: "CCC"),
                               app(10, under: 20, in: "AAA", startedAgo: 600), app(11, under: 21, in: "BBB", startedAgo: 600),
                               app(12, under: 21, in: "BBB", startedAgo: 30), app(13, under: 22, in: "CCC", startedAgo: 600)], taken: t0)
        let three = [sims[0], sims[1], Sim(udid: "CCC", name: "Duo", runtime: "iOS-27-0", booted: true)]
        var s = State()
        s.simReturned = ["AAA": t0.addingTimeInterval(-60), "BBB": t0.addingTimeInterval(-60)]
        _ = Scheduler.idleSims(&s, sims: three, procs: procs, config: c, now: t0)
        #expect(Set(s.simIdleSince.keys) == ["AAA"], "only AAA has nothing but leftovers running")
        #expect(Scheduler.idleSims(&s, sims: three, procs: procs, config: c, now: t0.addingTimeInterval(180)).map(\.udid) == ["AAA"])
    }

    /// The same goes for processes outside the simulator that name it: a helper such as idb_companion that was already
    /// running when the simulator was given back does not keep it booted, one started later does, and an xcodebuild
    /// (a watched process) always does. With idleShutdownIgnoresIdb (the default), no idb_companion keeps it booted
    @Test func helpersLeftByTheHolderDoNotKeepItBooted() {
        var c = Config()
        c.idleShutdownMinutes = 3
        c.idleShutdownIgnoresIdb = false
        let t0 = Date()
        func idb(_ pid: Int32, for udid: String, startedAgo: Int) -> Proc {
            Proc(pid: pid, ppid: 1, args: "/opt/homebrew/bin/idb_companion --udid \(udid) --grpc-domain-sock /tmp/idb/\(udid)_companion.sock",
                 elapsed: startedAgo)
        }
        // All four were given back a minute ago
        let procs = ProcTable([idb(10, for: "AAA", startedAgo: 3600), idb(11, for: "BBB", startedAgo: 30),
                               Proc(pid: 12, ppid: 1, args: "xcodebuild test -destination id=CCC", elapsed: 3600),
                               idb(13, for: "EEE", startedAgo: 3600)], taken: t0)
        let four = [sims[0], sims[1], sims[2], sims[4]]
        var s = State()
        s.simReturned = Dictionary(uniqueKeysWithValues: four.map { ($0.udid, t0.addingTimeInterval(-60)) })
        s.simReturned["EEE"] = nil   // never lent
        _ = Scheduler.idleSims(&s, sims: four, procs: procs, config: c, now: t0)
        #expect(Set(s.simIdleSince.keys) == ["AAA"], "only AAA has nothing but a helper left by its holder")
        #expect(Scheduler.idleSims(&s, sims: four, procs: procs, config: c, now: t0.addingTimeInterval(180)).map(\.udid) == ["AAA"])

        // On by default: idb_companion never counts, whenever it started and whether or not xq lent the simulator
        #expect(Config().idleShutdownIgnoresIdb)
        c.idleShutdownIgnoresIdb = true
        var s2 = State()
        s2.simReturned = s.simReturned
        _ = Scheduler.idleSims(&s2, sims: four, procs: procs, config: c, now: t0)
        #expect(Scheduler.idleSims(&s2, sims: four, procs: procs, config: c, now: t0.addingTimeInterval(180)).map(\.udid) == ["AAA", "BBB", "EEE"],
                "the xcodebuild on CCC still counts")

        // A script in watch counts the same way, run through its interpreter as well
        c.watch = ["xcodebuild", "uitest.sh"]
        let script = ProcTable([Proc(pid: 14, ppid: 1, args: "/bin/zsh scripts/uitest.sh FFF", elapsed: 3600)], taken: t0)
        var s3 = State()
        s3.simReturned = ["FFF": t0.addingTimeInterval(-60)]
        _ = Scheduler.idleSims(&s3, sims: [sims[5]], procs: script, config: c, now: t0)
        #expect(s3.simIdleSince.isEmpty, "a watched script that names FFF keeps it booted, whenever it started")
    }

    /// Store.update notes when a simulator is given back, whatever gave it back: a lease removed, or a job that named it ending
    @Test func storeNotesWhenASimulatorIsGivenBack() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-returned-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            try Store.update { s in
                s.leases = [Lease(udid: "AAA", name: "17e", label: "manual")]
                s.jobs = [Job(id: 1, label: "ui", cwd: "/w", argv: ["x"], wrapperPid: 100, sims: ["BBB"])]
                s.nextId = 2
                Scheduler.start(1, in: &s, sims: [])
            }
            #expect(Store.readState().simReturned.isEmpty, "nothing was given back yet")
            let before = Date()
            try Store.update { s in s.leases.removeAll() }
            #expect(Set(Store.readState().simReturned.keys) == ["AAA"])
            try Store.update { s in Scheduler.finish(1, status: 0, in: &s) }
            let returned = Store.readState().simReturned
            #expect(Set(returned.keys) == ["AAA", "BBB"])
            #expect(returned.values.allSatisfy { $0 >= before.addingTimeInterval(-1) })
            // A waiting job that leaves the queue was never lent its simulator: nothing is given back
            try Store.update { s in
                s.jobs = [Job(id: 2, label: "waits", cwd: "/w", argv: ["x"], wrapperPid: 101, sims: ["CCC"])]
                s.nextId = 3
            }
            try Store.update { s in s.jobs.removeAll() }
            #expect(Store.readState().simReturned["CCC"] == nil, "CCC was asked for but never lent")
        }
    }
}

/// Shutting a simulator down by hand (the menu's Shut down)
@Suite struct ShutdownByHandTests {
    /// Only when nobody has it, no job asked for it, nobody waits for it, and it is not in keepBooted
    @Test func onlyWhenNobodyHasIt() {
        var c = Config()
        c.keepBooted = ["ddd"]
        var s = State()
        s.leases = [Lease(udid: "AAA", name: "17e", label: "manual")]
        s.jobs = [Job(id: 1, label: "ui", cwd: "/w", argv: ["x"], wrapperPid: 100, sims: ["BBB"])]
        s.simWaits = [SimWait(id: 2, udid: "CCC", name: "Duo", label: "recording", waiter: 300, owner: nil, minutes: 10)]
        #expect(Scheduler.shutdownBlocker("AAA", state: s, config: c) == "it is lent to manual")
        #expect(Scheduler.shutdownBlocker("BBB", state: s, config: c) == "#1 ui has it")
        #expect(Scheduler.shutdownBlocker("CCC", state: s, config: c) == "#2 recording waits for it")
        #expect(Scheduler.shutdownBlocker("DDD", state: s, config: c) == "it is kept booted (keepBooted in the config)")
        #expect(Scheduler.shutdownBlocker("EEE", state: s, config: c) == nil)
    }

    /// A lent simulator is refused without running simctl, and its loan stays
    @Test func refusesALentSimulator() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-shutdown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { s in s.leases = [Lease(udid: "AAA", name: "17e", label: "manual")] }
            let sim = Sim(udid: "AAA", name: "17e", runtime: "iOS-27-0", booted: true)
            await #expect(throws: XQError.self) { try await Sims.shutdownNow(sim, by: "test") }
            #expect(Store.readState().leases.map(\.label) == ["manual"])
        }
    }
}

/// Free-CPU rules: squeeze, allowed cores, subtracting jobs inside xq
@Suite struct CPURoomTests {
    let e = Estimate(cores: 2, gb: 1, source: "test")
    // Load 9.5 on 10 cores: 0.5 cores free
    let busy = Resources(cores: 10, load1: 9.5, availableGB: 30, totalGB: 64, thermal: 0)

    /// Settings for measuring the whole machine
    var machine: Config {
        var c = Config()
        c.cpuScope = "machine"
        return c
    }

    @Test func machineScopeNeedsTheWholeEstimate() {
        #expect(Planner.shortage(e, config: machine, resources: busy) != nil)
    }

    /// By default only build and simulator cores are counted (admits even when other apps cause high load)
    @Test func buildsScopeIgnoresOtherApps() {
        #expect(Planner.shortage(e, config: Config(), resources: busy, buildCores: 7) == nil, "10 − 7 = 3 ≧ 2")
        #expect(Planner.shortage(e, config: Config(), resources: busy, buildCores: 8.5) != nil)
        let procs = ProcTable([
            Proc(pid: 10, ppid: 1, args: "xq run", cpu: 0),
            Proc(pid: 11, ppid: 10, args: "xcodebuild test", cpu: 150),
            Proc(pid: 20, ppid: 1, args: "launchd_sim /Devices/S1/data/var/run/launchd_bootstrap.plist", cpu: 0),
            Proc(pid: 21, ppid: 20, args: "SpringBoard", cpu: 50),
            Proc(pid: 22, ppid: 1, args: "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/SimMetalHost", cpu: 20),
            Proc(pid: 30, ppid: 1, args: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", cpu: 300),
            Proc(pid: 40, ppid: 1, args: "/usr/bin/xcodebuild build", cpu: 100),
        ])
        #expect(abs(procs.buildCores(roots: [10, 40]) - 3.2) < 0.001, "Chrome is not counted")
    }

    @Test func squeezeTakesAnyFreeCoreButNotNone() {
        var c = machine
        c.squeeze = true
        #expect(Planner.shortage(e, config: c, resources: busy) == nil)
        var full = busy
        full.load1 = 10.2
        #expect(Planner.shortage(e, config: c, resources: full) != nil, "not admitted without free CPU")
        var hot = busy
        hot.thermal = 2
        #expect(Planner.shortage(e, config: c, resources: hot) != nil, "thermal state is checked")
        var tight = busy
        tight.availableGB = 5
        #expect(Planner.shortage(e, config: c, resources: tight) != nil, "memory is checked")
    }

    @Test func coreLimitAllowsLoadAboveTheCoreCount() {
        var c = machine
        c.coreLimit = 15
        var r = busy
        r.load1 = 12.5
        #expect(Planner.shortage(e, config: c, resources: r) == nil, "15 − 12.5 = 2.5 ≧ 2")
        r.load1 = 13.5
        #expect(Planner.shortage(e, config: c, resources: r) != nil)
        // The limit is also computed from the allowed cores
        c.jobCores = 1.5
        c.jobGB = 1
        let cap = Planner.capacity(config: c, resources: Resources(cores: 10, load1: 0, availableGB: 100, totalGB: 1000, thermal: 0), history: [])
        #expect(cap.slots == 10, "15 ÷ 1.5")
    }

    @Test func discountOwnJobsSubtractsWhatXqRuns() {
        var c = machine
        #expect(Planner.shortage(e, config: c, resources: busy, ownCores: 3) != nil, "not subtracted by default")
        c.discountOwnJobs = true
        #expect(Planner.shortage(e, config: c, resources: busy, ownCores: 3) == nil, "9.5 − 3 = 6.5 → 3.5 free")
        // Cores of jobs inside xq: descendants and borrowed simulators
        var s = State()
        s.jobs = [Job(id: 1, label: "ui", cwd: "/w", argv: ["x"], wrapperPid: 10, sims: ["S1"])]
        Scheduler.start(1, in: &s, sims: [Sim(udid: "S1", name: "17e", runtime: "iOS-27-0", booted: true)])
        let procs = ProcTable([
            Proc(pid: 10, ppid: 1, args: "xq run", cpu: 0),
            Proc(pid: 11, ppid: 10, args: "xcodebuild test", cpu: 150),
            Proc(pid: 20, ppid: 1, args: "launchd_sim /Devices/S1/data/var/run/launchd_bootstrap.plist", cpu: 0),
            Proc(pid: 21, ppid: 20, args: "SpringBoard", cpu: 50),
            Proc(pid: 30, ppid: 1, args: "Xcode", cpu: 300),
        ])
        #expect(abs(Scheduler.ownCores(state: s, procs: procs) - 2) < 0.001)
    }
}

/// CPU is judged by time actually used (the 1-minute load is inflated by simulators)
@Suite struct MeasuredCPUTests {
    @Test func measuredBusyCoresWinOverTheLoadAverage() async {
        let e = Estimate(cores: 2, gb: 1, source: "test")
        let r = Resources(cores: 10, load1: 229, availableGB: 30, totalGB: 64, thermal: 0, busyCores: 5.5)
        var c = Config()
        c.cpuScope = "machine"
        #expect(Planner.shortage(e, config: c, resources: r) == nil, "admitted at load 229 if 4.5 cores of CPU are free")
        let m = await Resources.measured(over: .milliseconds(200))
        #expect(m.busyCores.map { $0 >= 0 && $0 <= Double(m.cores) } == true)
    }
}

/// Limit by sims (policy: sims): CPU cores are ignored. Memory, memory pressure and thermal state are checked
@Suite struct SimsModeTests {
    var config: Config {
        var c = Config()
        c.policy = "sims"
        c.jobGB = 8
        c.reserveGB = 4
        return c
    }

    @Test func ignoresCoresButWatchesMemory() {
        let e = Estimate(cores: 4, gb: 8, source: "test")
        var r = Resources(cores: 10, load1: 230, availableGB: 30, totalGB: 64, thermal: 0, busyCores: 10)
        #expect(Planner.shortage(e, config: config, resources: r, buildCores: 50) == nil, "admitted even with the CPU full")
        r.memoryPressure = 2
        #expect(Planner.shortage(e, config: config, resources: r)?.contains("memory pressure") == true)
        r.memoryPressure = 1
        r.availableGB = 10
        #expect(Planner.shortage(e, config: config, resources: r)?.contains("free memory") == true)
        r.availableGB = 30
        r.thermal = 2
        #expect(Planner.shortage(e, config: config, resources: r) != nil)
    }

    @Test func capacityComesFromMemoryOnly() {
        let r = Resources(cores: 2, load1: 0, availableGB: 60, totalGB: 64, thermal: 0)
        let cap = Planner.capacity(config: config, resources: r, history: [])
        #expect(cap.slots == 7, "(64 − 4) ÷ 8, even with only 2 cores")
        var c = config
        c.maxSlots = 3
        #expect(Planner.capacity(config: c, resources: r, history: []).slots == 3, "a written value wins")
    }
}

/// Custom policy
@Suite struct PolicyTests {
    let ctx: [String: Any] = ["occupied": 2, "machine": ["cores": 10], "config": ["policyOptions": ["maxJobs": 2]]]

    @Test func decideAnswersAreRead() {
        let wait = "function decide(ctx) { return ctx.occupied >= ctx.config.policyOptions.maxJobs ? {allow: false, reason: 'too many'} : {allow: true} }"
        #expect(Policy.run(source: wait, name: "p.js", context: ctx) == .decided(.init(allow: false, reason: "too many")))
        #expect(Policy.run(source: "function decide(c) { return true }", name: "p.js", context: ctx) == .decided(.init(allow: true, reason: "")))
        if case .decided(let d) = Policy.run(source: "function decide(c) { return false }", name: "p.js", context: ctx) {
            #expect(!d.allow && d.reason.contains("p.js"), "without a reason, the script name is used")
        } else {
            Issue.record("could not read false")
        }
        #expect(Policy.run(source: "function decide(c) { }", name: "p.js", context: ctx) == .builtin, "undefined means built-in")
    }

    @Test func brokenScriptsFallBack() {
        guard case .failed = Policy.run(source: "function decide(c) { return c.nai.nai }", name: "p.js", context: ctx) else {
            Issue.record("missed the error"); return
        }
        guard case .failed = Policy.run(source: "var x = 1", name: "p.js", context: ctx) else { Issue.record("no decide"); return }
        guard case .failed = Policy.run(source: "function decide(c) { return 3 }", name: "p.js", context: ctx) else {
            Issue.record("odd answer"); return
        }
    }

    /// With a policy, the script decides beyond slots. xq still enforces simulator leases
    @Test func policyReplacesTheRoomCheckOnly() {
        var s = State()
        let now = Date()
        s.jobs = [Job(id: 1, label: "a", cwd: "/w/a", argv: ["x"], wrapperPid: 100, sims: []),
                  Job(id: 2, label: "b", cwd: "/w/b", argv: ["x"], wrapperPid: 101, sims: ["S1"])]
        Scheduler.start(1, in: &s, sims: [], now: now)
        let procs = ProcTable([Proc(pid: 100, ppid: 1, args: "xq run"), Proc(pid: 101, ppid: 1, args: "xq run")])
        let hot = Resources(cores: 10, load1: 500, availableGB: 1, totalGB: 64, thermal: 3)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: Config(), resources: { hot },
                                  policy: .init(allow: true, reason: ""), now: now) == nil, "admitted when the script allows it")
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: Config(), resources: { hot },
                                  policy: .init(allow: false, reason: "not yet"), now: now) == .policy("not yet"))
        var leased = s
        leased.leases.append(Lease(udid: "S1", name: "17e", label: "manual"))
        guard case .simLeased? = Scheduler.blocker(for: 2, state: leased, procs: procs, config: Config(), resources: { hot },
                                                   policy: .init(allow: true, reason: ""), now: now) else {
            Issue.record("allowed use of a leased simulator"); return
        }
    }

    @Test func examplesRunAgainstARealContext() throws {
        let r = Resources(cores: 10, load1: 3, availableGB: 40, totalGB: 64, thermal: 0, busyCores: 3)
        let c = Policy.context(job: nil, state: State(), procs: ProcTable([]), config: Config(), resources: r, builtin: nil)
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../policies")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".js") }
        #expect(names.contains("recommended.js"))
        for name in names {
            let src = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            let out = Policy.run(source: src, name: name, context: c)
            if case .failed(let why) = out { Issue.record("\(name): \(why)") }
        }
    }
}

/// The real process table
@Suite struct RealProcTableTests {
    /// The table includes this process and its parent (otherwise live jobs would be considered dead)
    @Test func currentTableHasThisProcessAndItsParent() async {
        for _ in 0..<20 {
            let t = await ProcTable.current()
            #expect(t.alive(getpid()), "this process is missing (\(t.procs.count) entries)")
            #expect(t.alive(getppid()), "parent is missing (\(t.procs.count) entries)")
        }
    }
}

/// Choosing a policy
@Suite struct PolicyChoiceTests {
    @Test func namesResolveToBuiltinsOrScripts() throws {
        #expect(Policy.url(named: "cores") == nil)
        #expect(Policy.url(named: "sims") == nil)
        #expect(Policy.url(named: "/tmp/x.js")?.path == "/tmp/x.js")
        #expect(Policy.name(Config()) == "cores", "cores is the default")
        let sims = try JSONDecoder().decode(Config.self, from: Data(#"{"policy": "sims"}"#.utf8))
        #expect(Policy.name(sims) == "sims")
        #expect(Planner.bySims(sims))
    }
}

/// Where settings and policy scripts are found: the project's .xq, then ~/.xq, then the bundled policies
@Suite struct SettingsTests {
    func folders() throws -> (root: URL, settings: Settings) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("xq-settings-\(UUID().uuidString)")
        for d in ["proj/.xq/policies", "proj/sub/deeper", "home/policies", "bundled"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(path)) }
        try write("proj/.xq/policies/team.js", "// team — the project's rule\nfunction decide() { return true }")
        try write("home/policies/team.js", "function decide() { return false }")
        try write("home/policies/mine.js", "function decide() { return false }")
        try write("bundled/recommended.js", "// recommended — bundled\nfunction decide() { return true }")
        try write("bundled/mine.js", "function decide() { return true }")
        try write("home/config.json", #"{"slots": 2, "policy": "recommended", "policyOptions": {"coreLimit": 15, "rampSeconds": 60}}"#)
        try write("proj/.xq/config.json", #"{"policy": "team", "policyOptions": {"coreLimit": 8}}"#)
        let project = Settings.projectDirectory(from: root.appendingPathComponent("proj/sub/deeper").path)
        return (root, Settings(project: project, user: root.appendingPathComponent("home"), bundled: root.appendingPathComponent("bundled")))
    }

    @Test func projectIsFoundFromASubfolder() throws {
        let (root, s) = try folders()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(s.project?.standardizedFileURL.path == root.appendingPathComponent("proj/.xq").standardizedFileURL.path)
        #expect(Settings.projectDirectory(from: root.appendingPathComponent("home").path)?.path.hasPrefix(root.path) != true)
    }

    @Test func policiesResolveProjectThenUserThenBundled() throws {
        let (root, s) = try folders()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(s.policyURL(named: "team").path.hasSuffix("proj/.xq/policies/team.js"))
        #expect(s.policyURL(named: "mine").path.hasSuffix("home/policies/mine.js"))
        #expect(s.policyURL(named: "recommended").path.hasSuffix("bundled/recommended.js"))
        #expect(s.policyURL(named: "/abs/x.js").path == "/abs/x.js")
        #expect(Policy.url(named: "cores", settings: s) == nil)
        let choices = Policy.choices(settings: s)
        #expect(choices.first { $0.name == "team" }?.kind == "project")
        #expect(choices.first { $0.name == "team" }?.summary == "the project's rule")
        #expect(choices.first { $0.name == "mine" }?.kind == "user")
        #expect(choices.first { $0.name == "recommended" }?.kind == "bundled")
        #expect(choices.filter { $0.name == "team" }.count == 1)
    }

    @Test func projectKeysAreLaidOverTheUsersConfig() throws {
        let (root, s) = try folders()
        defer { try? FileManager.default.removeItem(at: root) }
        let o = s.mergedConfig(userConfig: root.appendingPathComponent("home/config.json"))
        #expect(o["slots"] as? Int == 2)
        #expect(o["policy"] as? String == "team")
        let options = o["policyOptions"] as? [String: Any]
        #expect(options?["coreLimit"] as? Int == 8)
        #expect(options?["rampSeconds"] as? Int == 60)
    }
}
