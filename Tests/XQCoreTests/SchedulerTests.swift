import Foundation
import Testing
@testable import XQCore

extension Config {
    /// One at a time (ignores the machine)
    static var single: Config {
        var c = Config()
        c.maxSlots = 1
        return c
    }
}

@Suite struct SchedulerTests {
    static let xcb = "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"

    func job(_ id: Int, pid: Int32, sims: [String] = []) -> Job {
        Job(id: id, label: "j\(id)", cwd: "/w/p\(id)", argv: ["x"], wrapperPid: pid, sims: sims)
    }

    @Test func firstComeFirstServed() {
        var s = State()
        s.jobs = [job(1, pid: 100), job(2, pid: 200)]
        let procs = ProcTable([Proc(pid: 100, ppid: 1, args: "xq"), Proc(pid: 200, ppid: 1, args: "xq")])
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: .single) == .ahead(s.jobs[0]))
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: .single) == nil)
        Scheduler.start(1, in: &s, sims: [])
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: .single) == .full([s.jobs[0]], [], 1))
        Scheduler.finish(1, status: 0, in: &s)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: .single) == nil)
        #expect(s.history.map(\.status) == [0])
    }

    /// Waits for xcodebuild outside xq. An xcodebuild descended from an xq job is not considered outside
    @Test func foreignXcodebuildBlocksButInsideDoesNot() {
        var s = State()
        s.jobs = [job(1, pid: 100), job(2, pid: 200)]
        Scheduler.start(1, in: &s, sims: [])
        var procs = ProcTable([
            Proc(pid: 100, ppid: 1, args: "xq run"),
            Proc(pid: 101, ppid: 100, args: "/usr/bin/nice -n 10 tools/uitest.sh"),
            Proc(pid: 102, ppid: 101, args: "\(Self.xcb) test -scheme A"),
            Proc(pid: 200, ppid: 1, args: "xq run"),
        ])
        #expect(procs.foreign(watch: ["xcodebuild"], managedRoots: Scheduler.managedRoots(s)).isEmpty)
        Scheduler.finish(1, status: 0, in: &s)
        procs.procs.append(Proc(pid: 300, ppid: 1, args: "\(Self.xcb) build -scheme B id=ABC"))
        procs.procs.removeAll { [100, 101, 102].contains($0.pid) }
        guard case .full(_, let ps, _)? = Scheduler.blocker(for: 2, state: s, procs: procs, config: .single) else {
            Issue.record("did not wait for the xcodebuild outside xq")
            return
        }
        #expect(ps.map(\.pid) == [300])
    }

    /// Jobs whose xq run died and expired leases are cleaned up
    @Test func tidyRemovesDeadJobsAndExpiredLeases() {
        var s = State()
        s.jobs = [job(1, pid: 100, sims: ["S1"]), job(2, pid: 200)]
        Scheduler.start(1, in: &s, sims: [Sim(udid: "S1", name: "iPhone", runtime: "iOS-27-0", booted: true)])
        let now = Date()
        s.leases.append(Lease(udid: "S2", name: "iPad", label: "manual", until: now.addingTimeInterval(-1)))
        s.leases.append(Lease(udid: "S3", name: "Duo", label: "manual", until: now.addingTimeInterval(60)))
        s.leases.append(Lease(udid: "S4", name: "iPad", label: "script", until: now.addingTimeInterval(60), ownerPid: 999))
        let removed = Scheduler.tidy(&s, procs: ProcTable([Proc(pid: 200, ppid: 1, args: "xq")]), now: now)
        #expect(removed.map(\.id) == [1])
        #expect(s.jobs.map(\.id) == [2])
        #expect(s.leases.map(\.udid) == ["S3"], "job leases and expired leases are returned")
        #expect(s.history.last?.status == -1)
    }

    /// Jobs and leases added after the process table was taken are kept even if missing from it. An empty table removes nothing
    @Test func tidyKeepsJobsNewerThanTheTableAndIgnoresAnEmptyTable() {
        let table = ProcTable([Proc(pid: 1, ppid: 0, args: "launchd")], taken: Date().addingTimeInterval(-5))
        var s = State()
        s.jobs = [job(1, pid: 100)]
        s.leases = [Lease(udid: "S1", name: "iPad", label: "script", ownerPid: 999)]
        #expect(Scheduler.tidy(&s, procs: table).isEmpty)
        #expect(s.jobs.map(\.id) == [1])
        #expect(s.leases.count == 1)
        #expect(Scheduler.tidy(&s, procs: ProcTable([])).isEmpty, "nothing is removed when ps fails")
        #expect(s.jobs.map(\.id) == [1])
        #expect(Scheduler.tidy(&s, procs: ProcTable([Proc(pid: 1, ppid: 0, args: "launchd")])).map(\.id) == [1])
        #expect(s.leases.isEmpty)
    }

    @Test func leasedSimBlocksJobAndNeverUseIsRefused() {
        var s = State()
        s.jobs = [job(1, pid: 100, sims: ["S1"])]
        s.leases = [Lease(udid: "S1", name: "iPhone", label: "manual", until: Date().addingTimeInterval(60))]
        let procs = ProcTable([Proc(pid: 100, ppid: 1, args: "xq")])
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: .single) == .simLeased(s.leases[0]))
        var c = Config()
        c.neverUse = ["S9"]
        #expect(Scheduler.simBlocker("S9", state: State(), procs: procs, config: c, sims: []) != nil)
        #expect(Scheduler.simBlocker("S8", state: State(), procs: procs, config: c, sims: []) == nil)
    }

    /// Scripts run by a shell can be watched too (so nothing cuts in while they switch devices)
    @Test func watchesScriptsRunByAShell() {
        let t = ProcTable([
            Proc(pid: 1, ppid: 0, args: "launchd"),
            Proc(pid: 10, ppid: 1, args: "/bin/zsh Tools/uitest.sh iPhone"),
            Proc(pid: 11, ppid: 1, args: "/bin/zsh -c until ! pgrep -f [T]ools/uitest.sh; do sleep 30; done"),
            Proc(pid: 12, ppid: 1, args: "/usr/bin/nice -n 10 /bin/zsh tools/uitest.sh"),
        ])
        #expect(t.foreign(watch: ["xcodebuild", "uitest.sh"], managedRoots: []).map(\.pid) == [10, 12])
        #expect(t.foreign(watch: ["xcodebuild"], managedRoots: []).isEmpty)
    }

    /// A script that uses xq inside is not waited for while it is queued in xq (it does not wait for itself, and scripts do not wait on each other)
    @Test func scriptsQueuedInXqDoNotBlock() {
        var s = State()
        // A and B both run uitest.sh directly, and the xq run inside each is waiting
        s.jobs = [Job(id: 1, label: "B", cwd: "/w", argv: ["x"], wrapperPid: 21, sims: []),
                  Job(id: 2, label: "A", cwd: "/w", argv: ["x"], wrapperPid: 11, sims: [])]
        let procs = ProcTable([
            Proc(pid: 10, ppid: 1, args: "/bin/zsh tools/uitest.sh"), Proc(pid: 11, ppid: 10, args: "xq run"),
            Proc(pid: 20, ppid: 1, args: "/bin/zsh Tools/uitest.sh"), Proc(pid: 21, ppid: 20, args: "xq run"),
        ])
        var c = Config.single
        c.watch = ["xcodebuild", "uitest.sh"]
        #expect(Scheduler.blocker(for: 1, state: s, procs: procs, config: c) == nil, "B, which came first, can run")
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: c) == .ahead(s.jobs[0]))
        // While A is not queued in xq (switching devices), wait for A
        s.jobs.removeLast()
        guard case .full(_, let ps, _)? = Scheduler.blocker(for: 1, state: s, procs: procs, config: c) else {
            Issue.record("did not wait for a script that is not queued")
            return
        }
        #expect(ps.map(\.pid) == [10])
    }

    @Test func foreignXcodebuildMarksItsSimulator() {
        let sims = [Sim(udid: "2683EE69-8CCD", name: "iPhone 17e", runtime: "iOS-27-0", booted: true)]
        let p = Proc(pid: 5, ppid: 1, args: "\(Self.xcb) test -destination platform=iOS Simulator,id=2683EE69-8CCD")
        #expect(Sims.usedBy([p], sims: sims)["2683EE69-8CCD"] == p)
        #expect(Scheduler.simBlocker("2683EE69-8CCD", state: State(), procs: ProcTable([p]), config: Config(), sims: sims) != nil)
    }

    @Test func parsesPsAndSimctl() {
        let t = ProcTable.parse("  77336 76592   1-02:03:04 250.5 2097152 /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild -project A\n 5 1 00:07   0.0   1024 /bin/zsh\n")
        #expect(t.procs.count == 2)
        #expect(t.procs[0].command == "xcodebuild" && t.procs[0].elapsed == 86_400 + 2 * 3_600 + 3 * 60 + 4)
        #expect(t.procs[0].cpu == 250.5 && t.procs[0].rssKB == 2_097_152)
        #expect(t.procs[1].elapsed == 7 && t.procs[1].args == "/bin/zsh")
        let json = #"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"udid":"A","name":"iPhone Duo","state":"Shutdown"}],"com.apple.CoreSimulator.SimRuntime.iOS-27-1":[{"udid":"B","name":"iPhone Duo","state":"Booted"}]}}"#
        let sims = Sims.parse(Data(json.utf8))
        #expect(Sims.resolve("iPhone Duo", in: sims)?.udid == "B", "same name picks the newest OS")
        #expect(Sims.resolve("a", in: sims)?.udid == "A")
        #expect(sims.first { $0.udid == "B" }?.os == "iOS 27.1")
    }
}
