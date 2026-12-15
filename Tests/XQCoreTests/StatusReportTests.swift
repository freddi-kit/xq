import Foundation
import MCP
import Testing
@testable import XQCore

/// xq status --json and the structured content of the MCP tool status: one JSON, made from the same snapshot as the
/// text, with stable field names
@Suite struct StatusReportTests {
    let counts = CountsTests()

    func busy(_ now: Date) async -> Snapshot {
        var (s, procs) = counts.busy(now)
        s.history = [
            Done(id: 0, label: "old", project: "MyApp", status: nil, started: nil, ended: now.addingTimeInterval(-600)),
            Done(id: 9, label: "new", project: "Widgets", status: 65, started: now.addingTimeInterval(-90), ended: now,
                 xcode: "Xcode 27.0", avgCores: 1.5, peakGB: 2, policy: "cores"),
        ]
        var snap = await counts.snapshot(s, procs, now: now)
        snap.foreign = [Proc(pid: 900, ppid: 1, args: "/usr/bin/xcodebuild -scheme Sketchbook build", elapsed: 15)]
        return snap
    }

    /// Whole seconds, so that the dates survive ISO 8601 as they are
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func roundTripsAndAgreesWithTheText() async throws {
        let snap = await busy(Self.now)
        let report = StatusReport(snap, history: 5, now: Self.now)
        let text = try StatusReport.text(report)
        let back = try StatusReport.decoder.decode(StatusReport.self, from: Data(text.utf8))
        #expect(back == report)
        #expect(try StatusReport.text(back) == text)

        // The counts are the snapshot's, and the headings of the text say the same
        #expect(report.counts == snap.counts)
        let lines = Format.report(snap).components(separatedBy: "\n")
        #expect(lines.contains("Running: \(report.counts.running)"))
        #expect(lines.contains("Waiting: \(Format.waiting(report.counts))"))
        #expect(report.counts.waiting == report.waiting.count + report.simulatorWaits.count)
        #expect(report.counts.running == report.running.count && report.counts.outside == report.outside.count)
        let jobs: [StatusReport.JobInfo] = report.running + report.waiting.map(\.job)
        let usedLoans: Set<Int> = Set(jobs.flatMap { $0.loans ?? [] }.compactMap(\.id))
        #expect(report.counts.loansWithJobs == usedLoans.count)
        // The same numbers, in the same order, as the lines of the text
        let numbers = { (prefix: String) in lines.compactMap { l -> Int? in
            guard l.hasPrefix(prefix), let n = l.dropFirst(prefix.count).split(separator: " ").first else { return nil }
            return Int(n)
        } }
        let listed: [Int] = jobs.map(\.id) + report.simulatorWaits.map(\.id) + report.recent.map(\.id)
        #expect(numbers("  #") == listed)
        let recent = lines.drop { $0 != "Recent:" }
        #expect(recent.dropFirst().map { $0.split(separator: " ").first.map(String.init) } == report.recent.map { "#\($0.id)" })

        #expect(report.schema == StatusReport.schemaVersion && report.version == XQVersion.current)
        #expect(report.taken == Self.now && report.installedVersion == nil && report.restartNeeded == nil)
        #expect(report.slots == 1 && report.slotText == snap.slotText && report.room.text == snap.roomText)
        #expect(report.policy == "cores" && report.policyAnswer == .init(.builtin))
        #expect(report.machine.text == snap.resources.text && report.machine.thermal == "normal")
        #expect(report.outside.map(\.pid) == [900] && report.outside.map(\.name) == ["xcodebuild"] && report.outside.map(\.seconds) == [15])
        #expect(report.recent.map(\.result) == ["failed (65)", "cancelled"] && report.recent[0].seconds == 90)
        // The waits for a simulator, with the words of the text
        let room = try #require(report.simulatorWaits.last)
        #expect(room.id == 8 && room.blocker?.kind == "booted" && room.blocker?.admitWouldHelp == true)
        #expect(lines.contains("      why: \(room.blocker?.text ?? "-")"))
        // The loan with its job, and the job on the loan
        #expect(report.running[0].loans?.map(\.id) == [1])
        let phone = try #require(report.simulators?.first { $0.udid == counts.phone.udid })
        #expect(phone.lease?.usedBy == [3, 5] && phone.waiting?.map(\.id) == [6, 7])
        #expect(lines.contains("  \(phone.name) (\(phone.os)) \(phone.udid.prefix(8))  \(phone.status)"))
    }

    /// The keys a reader finds, with null where 0.7.0's MCP status had null
    @Test func fieldNames() async throws {
        let snap = await busy(Self.now)
        let json = StatusReport.object(StatusReport(snap, history: 5, now: Self.now))
        #expect(Set(json.keys) == ["schema", "version", "taken", "policy", "config", "slots", "slotText", "room", "policyAnswer",
                                   "machine", "counts", "running", "waiting", "simulatorWaits", "loans", "outside", "simulators",
                                   "recent", "late"])
        #expect(json["late"] as? [String] == [], "everything answered: empty, and simulatorsAsOf left out")
        #expect(json["schema"] as? Int == 1 && json["taken"] as? String == "2027-01-15T08:00:00Z")
        let machine = try #require(json["machine"] as? [String: Any])
        #expect(machine["busyCores"] is NSNull, "not measured: null, as before")
        let waiting = try #require((json["waiting"] as? [[String: Any]])?.first)
        #expect(waiting["id"] as? Int == 5 && waiting["position"] as? Int == 1 && waiting["phase"] as? String == "waiting")
        #expect(waiting["blocker"] is [String: Any] && waiting["job"] == nil, "the job's fields sit in the same object")
        let recent = try #require(json["recent"] as? [[String: Any]])
        #expect(recent[1]["exitStatus"] is NSNull && recent[1]["started"] == nil)
        // Nothing in the way of the head: its blocker is null, not left out
        var quiet = State()
        quiet.jobs = [Job(id: 1, label: "MyApp", cwd: "/w/MyApp", argv: ["xcodebuild"], wrapperPid: 10, sims: [])]
        let free = await Snapshot.make(state: quiet, config: Config(), procs: ProcTable([]), sims: [], resources: CountsTests.roomy,
                                       evaluatePolicy: false, now: Self.now)
        let head = try #require((StatusReport.object(StatusReport(free, now: Self.now))["waiting"] as? [[String: Any]])?.first)
        #expect(head.keys.contains("blocker") && head["blocker"] is NSNull)
        #expect(StatusReport.object(StatusReport(free))["simulators"] == nil, "simulators not read: left out")

        // A missing value reads as nil, as null does
        let decision = try StatusReport.decoder.decode(StatusReport.Decision.self, from: Data(#"{"kind": "admit", "by": "MCP", "at": "2027-01-15T08:00:00Z", "text": "admitted (MCP)"}"#.utf8))
        #expect(decision.reason == nil && decision.kind == "admit")
        #expect(StatusReport.PolicyAnswer(.decided(.init(allow: false, reason: "busy"))).allow == false)
        #expect(StatusReport.object(StatusReport.PolicyAnswer(.failed("boom"))) as? [String: String] == ["kind": "failed", "error": "boom"])
    }

    /// The MCP tool status: the same object as structured content, plus the server's own two fields, and the text
    @Test func mcpStatusIsTheSameObject() async throws {
        let snap = await busy(Self.now)
        let answer = XQMCP.status(snap, history: 5, installed: "9.9.9", now: Self.now)
        var report = StatusReport(snap, history: 5, now: Self.now)
        report.installedVersion = "9.9.9"
        report.restartNeeded = true
        let structured = try XQMCP.value(answer.json)
        #expect(structured == (try XQMCP.value(StatusReport.object(report))))
        #expect(answer.text.contains("\n" + Format.report(snap, history: 5)))
        let decoded = try StatusReport.decoder.decode(StatusReport.self, from: JSONEncoder().encode(structured))
        #expect(decoded == report)

        // It fits the declared output schema: the required keys, of the declared types
        let tool = try #require(XQMCP.tools.first { $0.name == "status" })
        let schema = try #require(tool.outputSchema?.objectValue)
        let properties = try #require(schema["properties"]?.objectValue)
        let object = try #require(structured.objectValue)
        for case .string(let key) in schema["required"]?.arrayValue ?? [] { #expect(object[key] != nil, "missing \(key)") }
        for (key, value) in object {
            let type = try #require(properties[key]?.objectValue?["type"]?.stringValue, "\(key) is not declared")
            switch (type, value) {
            case ("string", .string), ("integer", .int), ("boolean", .bool), ("array", .array), ("object", .object): break
            case ("number", .int), ("number", .double): break
            default: Issue.record("\(key): \(value) is not \(type)")
            }
        }
    }

    @Test func historyAndSimulatorLists() async throws {
        let snap = await busy(Self.now)
        let history = HistoryReport(snap.state, count: 1)
        #expect(history.jobs.map(\.id) == [9] && history.schema == 1, "oldest first, the last count")
        #expect(XQMCP.history(snap.state, count: 1).json["jobs"] as? [[String: Any]] != nil)
        let again = try StatusReport.decoder.decode(HistoryReport.self, from: Data(try StatusReport.text(history).utf8))
        #expect(again == history)

        let sims = SimListReport(snap, now: Self.now)
        #expect(sims.simulators.map(\.udid) == snap.sims.map(\.udid) && sims.maxBooted == 2 && sims.booted == 2)
        let report = StatusReport(snap, now: Self.now)
        #expect(sims.simulators.first { $0.udid == counts.phone.udid } == report.simulators?.first { $0.udid == counts.phone.udid })
        var unlimited = snap
        unlimited.config.maxBootedSimulators = nil
        #expect(StatusReport.object(SimListReport(unlimited))["maxBooted"] is NSNull)
        #expect(try StatusReport.decoder.decode(SimListReport.self, from: Data(try StatusReport.text(SimListReport(unlimited)).utf8)).maxBooted == nil)
    }
}
