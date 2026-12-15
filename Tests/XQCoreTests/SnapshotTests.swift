import Foundation
import Testing
@testable import XQCore

/// The text of xq status and the menu: one line per simulator, the slots, whether one more job fits, and the report
@Suite struct SnapshotTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)
    static let hot = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 3)
    static let ios27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"

    /// Fixed estimates, so the text does not depend on this Mac
    var config: Config {
        var c = Config()
        c.jobCores = 4
        c.jobGB = 6
        c.reserveGB = 4
        c.rampSeconds = 0
        return c
    }

    /// Job 1 runs in MyApp; job 2 waits in Widgets (another folder, so only the room check stops it)
    func busy() -> (State, ProcTable) {
        var s = State()
        s.jobs = [
            Job(id: 1, label: "MyApp build", cwd: "/w/MyApp", argv: ["xcodebuild", "build"], wrapperPid: 101, sims: []),
            Job(id: 2, label: "Widgets build", cwd: "/w/Widgets", argv: ["xcodebuild", "build"], wrapperPid: 102, sims: []),
        ]
        s.nextId = 3
        Scheduler.start(1, in: &s, sims: [], now: Date().addingTimeInterval(-60))
        return (s, ProcTable([Proc(pid: 101, ppid: 1, args: "xq run"), Proc(pid: 102, ppid: 1, args: "xq run")]))
    }

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-snapshot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("policies"), withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"]}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    // MARK: Format helpers

    @Test func durationsAndCommandLines() {
        #expect(Format.duration(-5) == "0 sec")
        #expect(Format.duration(59) == "59 sec")
        #expect(Format.duration(60) == "1 min")
        #expect(Format.duration(3_599) == "59 min")
        #expect(Format.duration(3_600) == "1 h 0 min")
        #expect(Format.duration(7_380) == "2 h 3 min")

        let then = Date(timeIntervalSince1970: 1_000_000)
        #expect(Format.since(nil) == "")
        #expect(Format.since(then, now: then.addingTimeInterval(90)) == "1 min")

        #expect(Format.command(["xcodebuild", "-scheme", "My App", "build"]) == "xcodebuild -scheme 'My App' build")
        #expect(Format.command([]) == "")

        #expect(Format.status(nil) == "cancelled")
        #expect(Format.status(0) == "succeeded")
        #expect(Format.status(-1) == "xq run died")
        #expect(Format.status(Format.timeRanOut) == "ran out of time")
        #expect(Format.status(65) == "failed (65)")
    }

    /// The gist of a command line: the program, the project or scheme, the actions; never cut in a word
    @Test func briefCommandLines() {
        #expect(Format.brief("/usr/bin/xcodebuild -project /Users/u/MyApp/MyApp.xcodeproj -scheme MyApp -destination id=X test")
            == "xcodebuild -project MyApp.xcodeproj -scheme MyApp test")
        #expect(Format.brief("xcodebuild -workspace /Users/u/W/Widgets.xcworkspace -target Widgets build-for-testing")
            == "xcodebuild -workspace Widgets.xcworkspace -target Widgets build-for-testing")
        #expect(Format.brief("/bin/zsh /Users/u/Sketchbook/Tools/uitest.sh --fast extra more") == "zsh uitest.sh --fast extra",
                "nothing known: the first three words after the program")
        #expect(Format.brief("xcodebuild -scheme") == "xcodebuild -scheme", "a name without its value")
        #expect(Format.brief("sleep") == "sleep")
        #expect(Format.brief("") == "")
    }

    @Test func historyLines() {
        let ended = Date(timeIntervalSince1970: 2_000_000_000)
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        let full = Done(id: 7, label: "MyApp test", project: "MyApp", status: 0, started: ended.addingTimeInterval(-125), ended: ended,
                        xcode: "Xcode 27.0", avgCores: 3.5, peakGB: 5, policy: "cores")
        #expect(Format.historyLine(full)
            == "#7  \(f.string(from: ended))  succeeded  2 min  MyApp test (MyApp)  Xcode 27.0  avg 3.5 cores, peak 5.0 GB  policy cores")
        let bare = Done(id: 8, label: "Widgets", project: "Widgets", status: nil, started: nil, ended: ended)
        #expect(Format.historyLine(bare) == "#8  \(f.string(from: ended))  cancelled  -  Widgets (Widgets)")
        let noPeak = Done(id: 9, label: "W", project: "W", status: 1, started: nil, ended: ended, avgCores: 1)
        #expect(Format.historyLine(noPeak).hasSuffix("avg 1.0 cores, peak 0.0 GB"))
    }

    // MARK: Simulators

    /// One line per simulator: booted or not, never lent, kept booted, who has it, how long until it is shut down,
    /// and who waits for it
    @Test func simulatorLines() async {
        let now = Date()
        let lent = Sim(udid: "AAAA0001-XQ", name: "iPhone 17e", runtime: Self.ios27, booted: true)
        let lentOff = Sim(udid: "AAAA0002-XQ", name: "iPhone Air", runtime: Self.ios27, booted: false)
        let outside = Sim(udid: "AAAA0003-XQ", name: "iPad mini", runtime: Self.ios27, booted: true)
        let never = Sim(udid: "AAAA0004-XQ", name: "iPad Air", runtime: Self.ios27, booted: true)
        let kept = Sim(udid: "AAAA0005-XQ", name: "iPad Pro", runtime: Self.ios27, booted: true)
        let waited = Sim(udid: "AAAA0006-XQ", name: "iPhone 17", runtime: Self.ios27, booted: false)
        let plain = Sim(udid: "AAAA0007-XQ", name: "iPhone 16", runtime: Self.ios27, booted: false)
        let all = [lent, lentOff, outside, never, kept, waited, plain]

        var c = config
        c.neverUse = [never.udid.lowercased()]
        c.keepBooted = [kept.udid]
        c.idleShutdownMinutes = 3
        var s = State()
        s.leases = [
            Lease(udid: lent.udid, name: lent.name, label: "MyApp shots", until: now.addingTimeInterval(600), id: 12),
            Lease(udid: lentOff.udid, name: lentOff.name, label: "Widgets"),
        ]
        s.simWaits = [
            SimWait(id: 14, udid: waited.udid, name: waited.name, label: "later", waiter: 300, owner: nil, minutes: 5),
            SimWait(id: 13, udid: waited.udid, name: waited.name, label: "recording", waiter: 300, owner: nil, minutes: 5),
        ]
        s.simIdleSince = [kept.udid: now.addingTimeInterval(-30), lentOff.udid: now.addingTimeInterval(-30)]
        let procs = ProcTable([Proc(pid: 900, ppid: 1, args: "/usr/bin/xcodebuild -destination id=\(outside.udid) test", elapsed: 42)])
        let snap = await Snapshot.make(state: s, config: c, procs: procs, sims: all, resources: Self.roomy, evaluatePolicy: false, now: now)

        #expect(snap.simUsers[outside.udid]?.pid == 900)
        #expect(Format.simLine(lent, in: snap) == "iPhone 17e (iOS 27.0) AAAA0001  booted, lent to #12 MyApp shots (ends in 9 min), "
                + "give back with xq sim give 12")
        #expect(Format.simLine(lentOff, in: snap) == "iPhone Air (iOS 27.0) AAAA0002  shut down, lent to Widgets")
        #expect(Format.simLine(outside, in: snap) == "iPad mini (iOS 27.0) AAAA0003  booted, outside xq: xcodebuild pid 900")
        #expect(Format.simLine(never, in: snap) == "iPad Air (iOS 27.0) AAAA0004  booted, never lent")
        #expect(Format.simLine(kept, in: snap) == "iPad Pro (iOS 27.0) AAAA0005  booted, kept booted, free, shutdown in 2 min")
        #expect(Format.simLine(waited, in: snap) == "iPhone 17 (iOS 27.0) AAAA0006  shut down, free, waiting: #13 recording, #14 later")
        #expect(Format.simLine(plain, in: snap) == "iPhone 16 (iOS 27.0) AAAA0007  shut down, free")

        // Worth showing: booted, lent, waited for, used outside xq, or named in the settings
        #expect(snap.notableSims.map(\.udid) == [lent, lentOff, outside, never, kept, waited].map(\.udid))
        #expect(snap.lease(lent.udid)?.id == 12 && snap.lease(plain.udid) == nil)

        // Shut down by hand only when booted and nobody has it, waits for it, or keeps it booted
        #expect(!snap.canShutDown(lent))
        #expect(!snap.canShutDown(kept))
        #expect(!snap.canShutDown(plain), "already shut down")
        #expect(snap.canShutDown(outside))
        #expect(!snap.idle, "an xcodebuild runs outside xq")

        let quiet = await Snapshot.make(state: State(), config: c, procs: ProcTable([]), sims: [], resources: Self.roomy,
                                        evaluatePolicy: false, now: now)
        #expect(quiet.idle && quiet.notableSims.isEmpty)

        // With idle shutdown off, no countdown
        c.idleShutdownMinutes = 0
        let off = await Snapshot.make(state: s, config: c, procs: procs, sims: all, resources: Self.roomy, evaluatePolicy: false, now: now)
        #expect(Format.simLine(kept, in: off) == "iPad Pro (iOS 27.0) AAAA0005  booted, kept booted, free")
    }

    // MARK: Slots and room

    /// The built-in rule: the automatic limit, a full Mac, a hot Mac, and room with the CPU used by builds
    @Test func roomUnderTheBuiltinRule() async {
        let (s, procs) = busy()
        let snap = await Snapshot.make(state: s, config: config, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        #expect(snap.occupied == 1)
        #expect(snap.slotText.hasPrefix("limit 2 (automatic: 10 cores ÷ 4.0, (64 − reserve 4.0) GB ÷ 6.0."), "\(snap.slotText)")
        let estimate = "4.0 cores, 6.0 GB per job (cores from config, memory from config)"
        #expect(snap.roomText == "room for one more (builds and simulators use 0.0/10 cores, \(estimate))", "\(snap.roomText)")
        #expect(snap.room.fits && snap.room.reason == estimate)

        // The whole Mac, or the sims policy: no line about builds
        var machine = config
        machine.cpuScope = "machine"
        let m = await Snapshot.make(state: s, config: machine, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        #expect(m.roomText == "room for one more (\(estimate))", "\(m.roomText)")
        var sims = config
        sims.policy = "sims"
        let bySims = await Snapshot.make(state: s, config: sims, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        #expect(bySims.roomText == "room for one more (\(estimate))", "\(bySims.roomText)")
        #expect(bySims.slotText.hasPrefix("limit 10 (automatic (by sims): (64 − reserve 4.0) GB ÷ 6.0 GB per job."), "\(bySims.slotText)")

        // Hot: no room, and why
        let hot = await Snapshot.make(state: s, config: config, procs: procs, sims: [], resources: Self.hot, evaluatePolicy: false)
        #expect(hot.roomText == "no room for one more: machine is very hot")
        #expect(!hot.room.fits && hot.room.reason == "machine is very hot")

        // As many as maxSlots run: full, whatever the machine says
        var maxed = config
        maxed.maxSlots = 1
        let full = await Snapshot.make(state: s, config: maxed, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        #expect(full.slotText == "limit 1 (config)")
        #expect(full.roomText == "no room for one more: 1 of at most 1 jobs at once are running")
        #expect(!full.room.fits && full.room.reason == "1 of at most 1 jobs at once are running")

        // A free slot: the next one starts without asking
        var two = config
        two.slots = 2
        let free = await Snapshot.make(state: s, config: two, procs: procs, sims: [], resources: Self.hot, evaluatePolicy: false)
        #expect(free.roomText == "room for one more (1 of 2 slots in use)")
        #expect(free.room.fits && free.room.reason == "1 of 2 slots in use")
    }

    /// The agent policy: the slots line, the timeout, and the room for an admitted job or none
    @Test func roomUnderTheAgentPolicy() async {
        var c = config
        c.policy = "agent"
        var (s, procs) = busy()
        let waiting = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        #expect(waiting.slotText == "policy: agent (an agent or a person admits each job, and each simulator to boot for a loan, beyond slots 1)")
        #expect(waiting.roomText == "no room for one more: waiting for an agent to admit it (xq admit 2, or the MCP tool admit)")
        #expect(!waiting.room.fits && waiting.room.reason.hasPrefix("an agent or a person admits each job, and each simulator to boot for a loan, beyond slots"))

        s.decide(2, .init(kind: .admit, reason: nil, by: "test"))
        let admitted = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        #expect(admitted.roomText == "#2 is admitted, so the room check is skipped")
        #expect(admitted.room.fits && admitted.room.reason == "#2 is admitted")

        s.jobs.removeAll { $0.id == 2 }
        c.agentTimeoutSeconds = 90
        let nobody = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        #expect(nobody.slotText == "policy: agent (an agent or a person admits each job, and each simulator to boot for a loan, beyond slots 1, or the built-in rule after 90 s)")
        #expect(nobody.roomText == "one more starts when an agent or a person admits it (xq admit, or the MCP tool admit)")
        #expect(!nobody.room.fits)
    }

    /// A policy script decides beyond slots: its answer, its failure (the built-in rule then), or nothing
    @Test func roomUnderAPolicyScript() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let script = home.appendingPathComponent("policies/gate.js")
        var c = config
        c.policy = "gate"
        let (s, procs) = busy()
        try await Store.$home.withValue(home) {
            func snap(_ source: String) async throws -> Snapshot {
                try Data(source.utf8).write(to: script)
                return await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy)
            }
            let no = try await snap(#"function decide(ctx) { return {allow: false, reason: "night builds only"} }"#)
            #expect(no.policy == .decided(.init(allow: false, reason: "night builds only")))
            #expect(no.slotText == "policy: gate.js (it decides beyond slots 1)")
            #expect(no.roomText == "no room for one more: night builds only (gate.js)")
            #expect(!no.room.fits && no.room.reason == "night builds only")
            #expect(no.headBlocker?.kind == "policy" && no.headBlocker?.text == "night builds only")

            let yes = try await snap(#"function decide(ctx) { return {allow: ctx.job.id == 2, reason: ""} }"#)
            #expect(yes.roomText == "room for one more (gate.js)")
            #expect(yes.room.fits)
            #expect(yes.headBlocker == nil)

            let why = try await snap(#"function decide(ctx) { return {allow: true, reason: "quiet hours"} }"#)
            #expect(why.roomText == "room for one more (gate.js: quiet hours)")

            let broken = try await snap(#"function decide(ctx) { throw new Error("boom") }"#)
            guard case .failed(let error) = broken.policy else { Issue.record("a throwing script did not fail"); return }
            #expect(error.contains("gate.js") && error.contains("boom"))
            #expect(broken.roomText.hasPrefix("policy failed: \(error) (using the built-in rule). room for one more ("), "\(broken.roomText)")
            #expect(!broken.room.fits && broken.room.reason == "policy failed: \(error)")

            let silent = try await snap("function decide(ctx) { }")
            #expect(silent.policy == .builtin)
            #expect(silent.roomText.hasPrefix("room for one more (builds and simulators use"))

            // Not asked when the caller says so
            let skipped = await Snapshot.make(state: s, config: c, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
            #expect(skipped.policy == .builtin)
        }
    }

    // MARK: The report

    @Test func reportOfAnIdleMac() async {
        let snap = await Snapshot.make(state: State(), config: config, procs: ProcTable([]), sims: [], resources: Self.roomy,
                                       evaluatePolicy: false)
        let lines = Format.report(snap).components(separatedBy: "\n")
        #expect(lines.first == "Machine: \(Self.roomy.text)")
        #expect(lines.contains("Running: none") && lines.contains("Waiting: none"))
        #expect(!lines.contains("Simulators:") && !lines.contains("Recent:") && !lines.contains("Running outside xq:"))
    }

    /// Running jobs (with their usage and what runs inside them), a take, waiting jobs with why and their
    /// decisions, programs outside xq, simulators and recent jobs
    @Test func reportOfABusyMac() async {
        let now = Date()
        let xcode = Xcode(app: "/Applications/Xcode.app", version: "27.0", build: "27A1", source: "test")
        var s = State()
        var build = Job(id: 1, label: "MyApp build", cwd: "/w/MyApp", argv: ["xcodebuild", "-scheme", "My App", "build"],
                        wrapperPid: 101, sims: [], xcode: xcode)
        build.solo = true
        build.childPid = 150
        var usage = Usage()
        usage.add(cores: 2, gb: 3)
        usage.add(cores: 4, gb: 2)
        build.usage = usage
        build.notes = [Job.Note("simUnknown", "MyApp names no simulator")]
        var take = Job(id: 2, label: "Widgets in Xcode", cwd: "/w/Widgets", argv: [], wrapperPid: 200, sims: [])
        take.agentTake = true
        var admitted = Job(id: 3, label: "Sketchbook test", cwd: "/w/Sketchbook", argv: ["xcodebuild", "test"], wrapperPid: 103, sims: [],
                           xcode: xcode)
        admitted.decision = .init(kind: .admit, reason: "small", by: "MCP")
        admitted.notes = [Job.Note("simLent", "iPhone 17e is lent to someone else")]
        admitted.solo = true
        var held = Job(id: 4, label: "Widgets test", cwd: "/w/Widgets2", argv: ["xcodebuild", "test"], wrapperPid: 104, sims: [])
        held.decision = .init(kind: .hold, reason: "later", by: "xq hold")
        s.jobs = [build, take, admitted, held]
        s.nextId = 5
        Scheduler.start(1, in: &s, sims: [], now: now.addingTimeInterval(-90))
        Scheduler.start(2, in: &s, sims: [], now: now.addingTimeInterval(-30))
        s.jobs[1].until = now.addingTimeInterval(1_800)
        s.history = [
            Done(id: 0, label: "first", project: "MyApp", status: 0, started: now.addingTimeInterval(-500), ended: now.addingTimeInterval(-380)),
            Done(id: 9, label: "gone", project: "Widgets", status: nil, started: nil, ended: now.addingTimeInterval(-100)),
        ]
        let sim = Sim(udid: "DDDD0001-XQ", name: "iPhone 17e", runtime: Self.ios27, booted: true)
        let procs = ProcTable([
            Proc(pid: 101, ppid: 1, args: "xq run"),
            Proc(pid: 150, ppid: 101, args: "/usr/bin/xcodebuild -scheme MyApp build", elapsed: 30),
            Proc(pid: 103, ppid: 1, args: "xq run"),
            Proc(pid: 104, ppid: 1, args: "xq run"),
            Proc(pid: 900, ppid: 1, args: "/usr/bin/xcodebuild -scheme Outside build", elapsed: 75),
        ])
        let snap = await Snapshot.make(state: s, config: config, procs: procs, sims: [sim], resources: Self.roomy,
                                       evaluatePolicy: false, now: now)
        #expect(snap.inside[1]?.map(\.pid) == [150])
        #expect(snap.foreign.map(\.pid) == [900])
        #expect(snap.occupied == 3)

        let report = Format.report(snap, history: 1)
        let lines = report.components(separatedBy: "\n")
        #expect(lines.contains("  #1 MyApp build (MyApp)  1 min  pid 150  Xcode 27.0  solo"), "\(report)")
        #expect(lines.contains("      xcodebuild -scheme 'My App' build"))
        #expect(lines.contains("      note simUnknown: MyApp names no simulator"))
        #expect(lines.contains("      usage: now 4.0 cores, 2.0 GB (avg 3.0 cores, peak 3.0 GB)"))
        #expect(lines.contains("      └ xcodebuild pid 150  30 sec"))
        #expect(lines.contains("  #2 Widgets in Xcode (Widgets)  30 sec  owner pid 200"), "\(report)")
        #expect(lines.contains("      a turn taken without a command (give it back with xq give 2), ends in 29 min"), "\(report)")
        #expect(lines.contains { $0.hasPrefix("  #3 Sketchbook test (Sketchbook)  waiting ") && $0.hasSuffix("  Xcode 27.0  solo") }, "\(report)")
        #expect(lines.contains("      why: #1 MyApp build runs alone"), "\(report)")
        #expect(lines.contains("      admitted (MCP): small"))
        #expect(lines.contains("      note simLent: iPhone 17e is lent to someone else"))
        #expect(lines.contains("      held (xq hold): later"), "not the head: its hold is shown as it is")
        #expect(lines.contains("Running outside xq:"))
        #expect(lines.contains("  xcodebuild pid 900  1 min  /usr/bin/xcodebuild -scheme Outside build"))
        #expect(lines.contains("Simulators:") && lines.contains("  iPhone 17e (iOS 27.0) DDDD0001  booted, free"),
                "\(report)")
        #expect(lines.contains("Recent:") && lines.contains("  #9 gone (Widgets)  cancelled  -"))
        #expect(!report.contains("#0 first"), "only the newest one")
        #expect(Format.report(snap, history: 5).contains("  #0 first (MyApp)  succeeded  2 min"))
    }

    /// The head's hold is its why: it is not repeated as a decision
    @Test func aHeldHeadShowsItsHoldOnce() async {
        var (s, procs) = busy()
        s.decide(2, .init(kind: .hold, reason: "after lunch", by: "menu"))
        let snap = await Snapshot.make(state: s, config: config, procs: procs, sims: [], resources: Self.roomy, evaluatePolicy: false)
        let report = Format.report(snap)
        #expect(report.contains("      why: held (menu): after lunch (until xq admit 2 or xq release 2)"), "\(report)")
        #expect(!report.contains("      held (menu): after lunch\n") && !report.hasSuffix("      held (menu): after lunch"))
    }

    /// Snapshot.take reads the state of the scratch home (and cleans it up) without simctl
    @Test func takeReadsTheState() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { s in
                s.jobs = [Job(id: 1, label: "MyApp build", cwd: "/w/MyApp", argv: ["xcodebuild"], wrapperPid: getpid(), sims: []),
                          Job(id: 2, label: "gone", cwd: "/w/Widgets", argv: ["xcodebuild"], wrapperPid: 999_999, sims: [])]
                s.nextId = 3
                Scheduler.start(1, in: &s, sims: [])
            }
            let sim = Sim(udid: "EEEE0001-XQ", name: "Sketchbook phone", runtime: Self.ios27, booted: true)
            // unlimited: a busy test machine may take longer than the time limit of ps (ProbesTests covers that)
            let snap = await Snapshot.take(sims: false, previousSims: [sim], light: true, unlimited: true)
            #expect(snap.state.jobs.map(\.id) == [1], "the job whose xq run is gone was cleaned up")
            #expect(snap.sims == [sim])
            #expect(snap.occupied == 1)
            #expect(snap.procs.real)
            #expect(snap.policy == .builtin)
        }
    }
}
