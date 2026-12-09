import Foundation
import Testing
@testable import XQCore

/// A process never waits for what it, or a process above it, already holds: the job or turn it runs inside, and
/// the simulators lent to it
struct SelfWaitTests {
    // shell 100 → xq run 200 (job #5) → script 300 → child 400; another shell 900
    let procs = ProcTable([
        Proc(pid: 100, ppid: 1, args: "-zsh"), Proc(pid: 200, ppid: 100, args: "xq run"),
        Proc(pid: 300, ppid: 200, args: "sh Tools/uitest.sh"), Proc(pid: 400, ppid: 300, args: "env -i xq run"),
        Proc(pid: 900, ppid: 1, args: "-zsh"),
    ])

    func state() -> State {
        var s = State()
        var job = Job(id: 5, label: "MyApp UI tests", cwd: "/Users/u/MyApp", argv: ["Tools/uitest.sh"], wrapperPid: 200, sims: [])
        job.phase = .running
        s.jobs = [job]
        s.leases = [
            Lease(udid: "S1", name: "iPhone 17e", label: "MyApp script", ownerPid: 300, id: 6),
            Lease(udid: "S2", name: "iPad Pro 11-inch (M5)", label: "someone", ownerPid: 900, id: 7),
            Lease(udid: "S3", name: "iPhone Duo", label: "by hand", id: 8),
        ]
        return s
    }

    @Test func findsTheJobAboveWithoutXQJobID() {
        // A script that cleared the environment is still inside job #5
        #expect(Turn.inside(400, jobId: nil, state: state(), procs: procs)?.id == 5)
        #expect(Turn.inside(900, jobId: nil, state: state(), procs: procs) == nil)
        // XQ_JOB_ID names it directly; a number that is not running is ignored
        #expect(Turn.inside(900, jobId: 5, state: state(), procs: procs)?.id == 5)
        #expect(Turn.inside(900, jobId: 6, state: state(), procs: procs) == nil)
    }

    @Test func loansAboveAreOnlyThisShells() {
        #expect(Turn.loansAbove(400, state: state(), procs: procs).map(\.id) == [6])
        #expect(Turn.loansAbove(900, state: state(), procs: procs).map(\.id) == [7])
        // A loan without an owner is nobody's to trace
        #expect(Turn.loansAbove(100, state: state(), procs: procs).isEmpty)
        let sims = [Sim(udid: "S1", name: "iPhone 17e", runtime: "iOS-27-0", booted: false),
                    Sim(udid: "S3", name: "iPhone Duo", runtime: "iOS-27-0", booted: false)]
        let kept = Turn.withoutLoansAbove(sims, pid: 400, state: state(), procs: procs)
        #expect(kept.sims.map(\.udid) == ["S3"] && kept.notes.map(\.kind) == ["simHeld"])
    }
}

/// The review's cases: loans are ours by owner, taker or number; a job passes a head that waits for its own loan;
/// xq wait follows the chain back to the caller
struct SelfWaitChainTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)
    // shell 100 → script 300 → xq run 310 (job #8); another shell 900 → xq run 910 (job #7)
    let procs = ProcTable([
        Proc(pid: 100, ppid: 1, args: "-zsh"), Proc(pid: 300, ppid: 100, args: "sh test.sh"),
        Proc(pid: 310, ppid: 300, args: "xq run"), Proc(pid: 900, ppid: 1, args: "-zsh"), Proc(pid: 910, ppid: 900, args: "xq run"),
    ])

    @Test func whoseLoanItIs() {
        var s = State()
        s.leases = [
            Lease(udid: "S1", name: "iPhone 17e", label: "by hand", id: 3, taker: 100),
            Lease(udid: "S2", name: "iPad", label: "an agent", ownerPid: 100, id: 4, agent: true),
            Lease(udid: "S3", name: "Duo", label: "other shell", id: 5, taker: 900),
        ]
        // The shell that took it, even without --owner
        #expect(Turn.loansAbove(310, state: s, procs: procs).map(\.id) == [3])
        // An agent's loan only by its number (XQ_JOB_ID); someone else's by number too, as with a turn
        #expect(Turn.loansAbove(310, jobId: 4, state: s, procs: procs).map(\.id) == [3, 4])
        #expect(Turn.loansAbove(910, state: s, procs: procs).map(\.id) == [5])
    }

    @Test func aJobPassesAHeadThatWaitsForItsOwnLoan() {
        var s = State()
        s.leases = [Lease(udid: "S1", name: "iPhone 17e", label: "test.sh", ownerPid: 300, id: 3)]
        // Someone else's job #7 waits for S1; the script's own job #8 needs no simulator
        s.jobs = [Job(id: 7, label: "Widgets tests", cwd: "/Users/u/Widgets", argv: ["xcodebuild", "test"], wrapperPid: 910, sims: ["S1"]),
                  Job(id: 8, label: "MyApp tests", cwd: "/Users/u/MyApp", argv: ["xcodebuild", "test"], wrapperPid: 310, sims: [])]
        let c = Config()
        #expect(Scheduler.blocker(for: 7, state: s, procs: procs, config: c, resources: { Self.roomy })?.kind == "simLeased")
        #expect(Scheduler.blocker(for: 8, state: s, procs: procs, config: c, resources: { Self.roomy }) == nil)
        // Someone else's script: no passing
        s.leases[0].ownerPid = 999
        #expect(Scheduler.blocker(for: 8, state: s, procs: procs, config: c, resources: { Self.roomy })?.kind == "ahead")
    }

    @Test func waitFollowsTheChainBackToTheCaller() {
        var s = State()
        var own = Job(id: 10, label: "outer", cwd: "/Users/u/MyApp", argv: ["sh", "x.sh"], wrapperPid: 310, sims: [])
        own.phase = .running
        let same = Job(id: 11, label: "same folder", cwd: "/Users/u/MyApp", argv: ["xcodebuild", "build"], wrapperPid: 910, sims: [])
        let behind = Job(id: 12, label: "behind", cwd: "/Users/u/Widgets", argv: ["xcodebuild", "build"], wrapperPid: 910, sims: [])
        s.jobs = [own, same, behind]
        let c = Config()
        // #11 waits for the same project as #10; #12 waits behind #11
        #expect(Scheduler.waitsOn(11, own: own, loans: [], state: s, procs: procs, config: c, resources: { Self.roomy }))
        #expect(Scheduler.waitsOn(12, own: own, loans: [], state: s, procs: procs, config: c, resources: { Self.roomy }))
        // Outside a job, nothing to wait on
        #expect(!Scheduler.waitsOn(12, own: nil, loans: [], state: s, procs: procs, config: c, resources: { Self.roomy }))
    }
}
