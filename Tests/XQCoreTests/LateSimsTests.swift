import Foundation
import Testing
@testable import XQCore

/// A running job whose processes name a simulator it did not borrow: a free one is lent to it, one lent to someone
/// else is noted
struct LateSimsTests {
    let sims = [
        Sim(udid: "AAAA-1", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: true),
        Sim(udid: "BBBB-1", name: "iPad Pro 11-inch (M5)", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: true),
        Sim(udid: "CCCC-1", name: "iPhone Duo", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: true),
    ]

    @Test func readsXcodebuildAndSimctl() {
        let argvs = [
            ["/usr/bin/xcodebuild", "-scheme", "MyApp", "-destination", "platform=iOS Simulator,name=iPhone 17e", "test-without-building"],
            ["/usr/bin/xcrun", "simctl", "io", "bbbb-1", "screenshot", "/Users/u/shot.png"],
            ["/usr/bin/xcodebuild", "-destination", "generic/platform=iOS Simulator", "build-for-testing"],
            ["/bin/sleep", "1"],
        ]
        #expect(argvs.filter(LateSims.mayName).count == 3)
        let found = LateSims.used(argvs, sims: sims)
        #expect(found.map(\.sim.udid) == ["AAAA-1", "BBBB-1"] && found.map(\.how) == ["xcodebuild -destination", "simctl"])
    }

    @Test func lendsFreeOnesAndNotesTheRest() {
        var s = State()
        var job = Job(id: 5, label: "MyApp UI tests", cwd: "/Users/u/MyApp", argv: ["Tools/uitest.sh"], wrapperPid: 10, sims: [])
        job.phase = .running
        s.jobs = [job]
        s.leases = [Lease(udid: "BBBB-1", name: "iPad Pro 11-inch (M5)", label: "someone", id: 3),
                    Lease(udid: "CCCC-1", name: "iPhone Duo", label: "the script", ownerPid: 20, id: 4)]
        let found = sims.map { LateSims.Found(sim: $0, how: "simctl") }
        let notes = LateSims.borrow(found, job: 5, mine: ["CCCC-1"], config: Config(), in: &s)
        #expect(notes.map(\.kind) == ["simFound", "simConflict"])
        #expect(s.jobs[0].sims == ["AAAA-1"] && s.leases.contains { $0.udid == "AAAA-1" && $0.jobId == 5 })
        #expect(notes[1].text.hasPrefix("iPad Pro 11-inch (M5) is used by simctl in this job but is lent to #3 someone"))
        // Once each: the same findings add nothing
        #expect(LateSims.borrow(found, job: 5, mine: ["CCCC-1"], config: Config(), in: &s).isEmpty)
        // When the job ends, the late loan goes with it
        Scheduler.finish(5, status: 0, in: &s)
        #expect(!s.leases.contains { $0.udid == "AAAA-1" })
    }

    @Test func readsTheExactArgumentsOfAProcess() {
        let mine = ProcTable.arguments(of: getpid())
        #expect(mine?.isEmpty == false && mine == CommandLine.arguments)
    }
}
