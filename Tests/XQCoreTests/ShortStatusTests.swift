import Foundation
import Testing
@testable import XQCore

/// xq status --short and the MCP tool status with short: one line per item, made from the StatusReport
@Suite struct ShortStatusTests {
    let report = StatusReportTests()
    static let now = StatusReportTests.now

    @Test func oneLinePerItem() async throws {
        let snap = await report.busy(Self.now)
        let r = StatusReport(snap, history: 5, now: Self.now)
        // The loan nobody's job uses is listed on its own; the ones jobs use are not
        #expect(r.loans.map(\.id) == [2] && r.loans[0].simulator.name == "iPad mini" && r.loans[0].seconds == 100)
        #expect(r.counts.loans == r.loans.count)

        let lines = ShortStatus.text(r).components(separatedBy: "\n")
        #expect(lines[0].hasPrefix("Machine: CPU unknown; "), "not measured, and not late either")
        #expect(!lines[0].contains("load"), "no load average")
        #expect(lines[0].contains("GB free; memory normal; thermal normal; "))
        #expect(Array(lines.dropFirst()) == [
            "#3  running   2 min  MyApp UI tests          iPhone 17e (loan #1)",
            "#4  running   1 min  Widgets build           iPad Pro (loan #9)",
            "#5  waiting   1 min  MyApp UI tests again    iPhone 17e (loan #1), #3 MyApp UI tests (MyApp), #4 Widgets build (Widgets) running (slots: 2)",
            "#6  waiting   1 min  Sketchbook screenshots  for iPhone 17e, lent to #1 MyApp UI sim",
            "#7  waiting   1 min  later                   for iPhone 17e (place 2), lent to #1 MyApp UI sim",
            "#8  waiting   1 min  recording               for iPhone Air, " + (r.simulatorWaits[2].blocker?.text ?? "-"),
            "#2  lent      1 min  Sketchbook shots        iPad mini, give with xq sim give 2",
            "-   outside  15 sec  xcodebuild              pid 900",
        ])
        #expect(!lines.contains { $0.contains("xcodebuild test") || $0.contains("Tools/build.sh") }, "no commands")

        // Cut to a width, never wrapped; without one, nothing is cut
        let cut = ShortStatus.text(r, width: 40).components(separatedBy: "\n")
        #expect(cut.count == lines.count && cut.allSatisfy { ShortStatus.width($0) <= 40 })
        #expect(cut[1] == "#3  running   2 min  MyApp UI tests")
        #expect(lines.contains { ShortStatus.width($0) > 40 })
    }

    @Test func machineLineAndEmptyQueue() async throws {
        var r = StatusReport(await report.busy(Self.now), now: Self.now)
        r.machine.busyCores = 6.6
        r.machine.busyCoresAvg = 9.4
        r.machine.cpuSamples = 14
        r.machine.cpuNearFull = true
        r.machine.availableGB = 12.3
        r.machine.totalGB = 32
        r.room.fits = false
        r.late = ["processes", "simulators"]
        #expect(ShortStatus.machineLine(r) == "Machine: CPU 6.6/\(r.machine.cores) cores in use, 9.4 avg over 1 min, near full; "
                + "12.3/32 GB free; memory normal; thermal normal; no room for one more; no answer in time: processes, simulators")
        r.machine.busyCores = nil
        r.late = ["cpu"]
        r.room.fits = true
        #expect(ShortStatus.machineLine(r).hasPrefix("Machine: CPU unknown (took too long); "))
        #expect(ShortStatus.machineLine(r).hasSuffix("; room for one more"))

        let empty = await Snapshot.make(state: State(), config: Config(), procs: ProcTable([]), sims: [], resources: CountsTests.roomy,
                                        evaluatePolicy: false, now: Self.now)
        let text = ShortStatus.text(StatusReport(empty, now: Self.now))
        #expect(text.components(separatedBy: "\n").last == "Nothing runs, waits or is lent.")
    }

    /// Turns, admits, holds, the jobs behind the head, and --sim all
    @Test func whyEachOneWaits() async throws {
        var s = State()
        let ago = { (seconds: Double) in Self.now.addingTimeInterval(-seconds) }
        let turn = Job(id: 1, label: "Xcode run", cwd: "/w/MyApp", argv: [], wrapperPid: 10, sims: ["FFFF0001-XQ"], created: ago(70))
        var all = Job(id: 2, label: "everything", cwd: "/w/Widgets", argv: ["xcodebuild", "test"], wrapperPid: 11, sims: [], created: ago(60))
        all.allSims = true
        var held = Job(id: 3, label: "held one", cwd: "/w/Sketchbook", argv: ["xcodebuild"], wrapperPid: 12, sims: [], created: ago(50))
        held.decision = Job.Decision(kind: .hold, reason: "after lunch", by: "MCP", at: ago(40))
        let lone = Job(id: 4, label: "unknown sim", cwd: "/w/Other", argv: ["xcodebuild"], wrapperPid: 13, sims: ["DEADBEEF-0000"],
                       created: ago(30))
        s.jobs = [turn, all, held, lone]
        Scheduler.start(1, in: &s, sims: [], now: ago(65))
        var config = Config()
        config.policy = "agent"
        let snap = await Snapshot.make(state: s, config: config, procs: ProcTable([10, 11, 12, 13].map { Proc(pid: $0, ppid: 1, args: "xq") }),
                                       sims: [CountsTests().phone], resources: CountsTests.roomy, evaluatePolicy: false, now: Self.now)
        let r = StatusReport(snap, now: Self.now)
        let lines = ShortStatus.text(r).components(separatedBy: "\n")
        #expect(lines[1].hasPrefix("#1  running") && lines[1].hasSuffix("Xcode run    turn, iPhone 17e"))
        #expect(lines[2].hasSuffix("everything   all simulators, waits for an admit"))
        #expect(lines[3].hasSuffix("held one     " + (held.decision?.text ?? "-")))
        #expect(lines[4].hasSuffix("unknown sim  DEADBEEF, behind #2"))
    }

    @Test func columnsOfWideCharacters() {
        #expect(ShortStatus.width("MyApp") == 5 && ShortStatus.width("テスト") == 6 && ShortStatus.width("e\u{301}") == 1)
        #expect(ShortStatus.cut("#1  テスト", to: 7) == "#1  テ", "a wide character that does not fit is left out whole")
        #expect(ShortStatus.cut("short", to: 80) == "short" && ShortStatus.cut("short", to: 0) == "short")
        let rows = [ShortStatus.Row(number: "#1", state: "running", time: "1 min", label: "テスト", detail: "iPhone 17"),
                    ShortStatus.Row(number: "#10", state: "lent", time: "12 sec", label: "MyApp", detail: "")]
        #expect(ShortStatus.table(rows) == ["#1   running   1 min  テスト  iPhone 17", "#10  lent     12 sec  MyApp"])
        let long = String(repeating: "x", count: 40)
        let wide = ShortStatus.table([ShortStatus.Row(number: "#1", state: "lent", time: "1 min", label: long, detail: "iPad"),
                                      ShortStatus.Row(number: "#2", state: "lent", time: "1 min", label: "a", detail: "iPad")])
        #expect(wide == ["#1  lent  1 min  \(long)  iPad", "#2  lent  1 min  a" + String(repeating: " ", count: 31) + "  iPad"])
    }

    /// The MCP tool status with short: the short text, the whole structured content
    @Test func mcpShort() async throws {
        let snap = await report.busy(Self.now)
        let answer = XQMCP.status(snap, history: 5, short: true, now: Self.now)
        var r = StatusReport(snap, history: 5, now: Self.now)
        r.installedVersion = XQVersion.current
        r.restartNeeded = false
        #expect(answer.text == ShortStatus.text(r))
        #expect(try XQMCP.value(answer.json) == (try XQMCP.value(StatusReport.object(r))))
        let stale = XQMCP.status(snap, history: 5, installed: "9.9.9", short: true, now: Self.now)
        #expect(stale.text.hasPrefix("xq \(XQVersion.current) (MCP server), but xq was reinstalled") && stale.text.contains("\nMachine: "))
        let tool = try #require(XQMCP.tools.first { $0.name == "status" })
        #expect(tool.inputSchema.objectValue?["properties"]?.objectValue?["short"] != nil)
    }
}
