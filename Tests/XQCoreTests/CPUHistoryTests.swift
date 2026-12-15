import Foundation
import Testing
@testable import XQCore

/// The last minute of CPU samples (CPUHistory): the file every xq shares, what the minute says, and where it is shown
/// (xq status, explain, ctx.machine, the MCP tool status). No test depends on the real load: the samples are made up
@Suite struct CPUHistoryTests {
    static let base = Date(timeIntervalSince1970: 1_800_000_000)

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-cpu-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"]}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    /// A busy Mac: 10 cores, 2 of them efficiency cores, a load average of 600
    static func machine(busy: Double? = 6.6, efficiency: Double? = 2) -> Resources {
        var r = Resources(cores: 10, load1: 600, availableGB: 30, totalGB: 64, thermal: 0, busyCores: busy)
        r.efficiencyCores = 2
        r.busyEfficiency = efficiency
        return r
    }

    /// A sample every 2 s for the last `seconds`, ending 1 s before now
    static func samples(_ busy: Double, efficiency: Double? = 2, seconds: Int = 60, now: Date = base) -> [CPUHistory.Sample] {
        stride(from: seconds - 1, through: 1, by: -2).map {
            CPUHistory.Sample(at: now.addingTimeInterval(-Double($0)), seconds: 0.5, busy: busy, efficiency: efficiency)
        }
    }

    // MARK: - What the minute says

    @Test func minuteOfNothingIsNil() {
        #expect(CPUHistory.minute([], now: Self.base) == nil)
    }

    /// Only the sample taken just now: shown alone, and it does not speak for the minute
    @Test func aSampleAlone() throws {
        let now = CPUHistory.Sample(at: Self.base, seconds: 0.5, busy: 6.6)
        let m = try #require(CPUHistory.minute([], now: Self.base, current: now))
        #expect(m.samples == 1 && m.avg == 6.6 && m.peak == 6.6 && m.efficiencyAvg == nil)
        #expect(m.seconds == 0.5 && !m.covers)
        var r = Self.machine(busy: 9.9)
        r.minute = m
        #expect(!r.cpuNearFull && r.cpuNotes.isEmpty)
        #expect(r.cpuText == "CPU 9.9/10 cores in use (one sample: no others from the last minute)")
    }

    /// The average is weighted by how long each sample measured; the peak is the busiest; old and future samples are
    /// left out; the reach is at most a minute
    @Test func averagePeakAndWindow() throws {
        let kept: [CPUHistory.Sample] = [
            .init(at: Self.base.addingTimeInterval(-90), seconds: 0.5, busy: 1),       // too old
            .init(at: Self.base.addingTimeInterval(-50), seconds: 30, busy: 8, efficiency: 2),
            .init(at: Self.base.addingTimeInterval(-10), seconds: 0.5, busy: 10, efficiency: 1),
            .init(at: Self.base.addingTimeInterval(30), seconds: 0.5, busy: 0),        // from the future
        ]
        let now = CPUHistory.Sample(at: Self.base, seconds: 0.5, busy: 4)
        let m = try #require(CPUHistory.minute(kept, now: Self.base, current: now))
        #expect(m.samples == 3)
        #expect(abs(m.avg - (8 * 30 + 10 * 0.5 + 4 * 0.5) / 31) < 1e-9)
        #expect(m.peak == 10)
        #expect(abs((m.efficiencyAvg ?? 0) - (2 * 30 + 1 * 0.5) / 30.5) < 1e-9, "only the samples that measured the E-cores")
        #expect(m.seconds == 60, "the 30 s sample started 80 s ago: the reach is capped at a minute")
        #expect(m.covers)

        // The sample just now is not counted twice when it is already in the file
        let again = try #require(CPUHistory.minute(kept + [now], now: Self.base, current: now))
        #expect(again.samples == 3)
    }

    /// Near full: the samples reach back far enough, and the average is at least 90 % of the cores
    @Test func nearFullAndEfficiencyFull() throws {
        var r = Self.machine()
        r.minute = CPUHistory.minute(Self.samples(9.5), now: Self.base, current: CPUHistory.Sample(at: Self.base, seconds: 0.5, busy: 6.6, efficiency: 2))
        let m = try #require(r.minute)
        #expect(m.covers && r.cpuNearFull && r.efficiencyFull)
        #expect(r.cpuText?.hasPrefix(String(format: "CPU 6.6/10 cores in use now, %.1f avg over 1 min (peak 9.5, 31 samples over 1 min)", m.avg)) == true,
                "\(r.cpuText ?? "")")
        #expect(r.text == (r.cpuText ?? "") + ", 30.0/64 GB free, memory pressure normal, thermal normal", "\(r.text)")
        #expect(!r.text.contains("load") && !r.text.contains("600"), "the load average is left out of the text")
        #expect(r.cpuNotes == [
            String(format: "warning: CPU near full for the last minute: %.1f/10 cores in use on average", m.avg),
            String(format: "E-cores full for the last minute: 2.0/2 efficiency cores in use on average (the other cores: %.1f/8)", m.avg - 2),
        ])
        for note in r.cpuNotes { #expect(!note.lowercased().contains("admit"), "a fact, not advice") }

        // Busy, but not near full; the E-cores full alone
        r.minute = CPUHistory.minute(Self.samples(8), now: Self.base)
        #expect(!r.cpuNearFull && r.efficiencyFull)
        #expect(r.cpuNotes.count == 1 && r.cpuNotes[0].hasPrefix("E-cores full"))

        // Full, but the samples reach back only 20 s: nothing is said about the minute
        r.minute = CPUHistory.minute(Self.samples(10, seconds: 20), now: Self.base)
        #expect(r.minute?.covers == false && !r.cpuNearFull && !r.efficiencyFull && r.cpuNotes.isEmpty)

        // A Mac with one kind of core (Intel): nothing about E-cores
        var intel = Resources(cores: 8, load1: 300, availableGB: 10, totalGB: 32, thermal: 0, busyCores: 7.9)
        intel.minute = CPUHistory.minute(Self.samples(7.9, efficiency: nil), now: Self.base)
        #expect(intel.efficiencyCores == nil && intel.cpuNearFull && !intel.efficiencyFull)
        #expect(intel.cpuNotes.count == 1 && intel.cpuNotes[0].hasPrefix("warning: CPU near full"))

        // Not sampled: nothing to say
        let bare = Self.machine(busy: nil)
        #expect(bare.cpuText == nil && !bare.cpuNearFull && bare.cpuNotes.isEmpty)
        #expect(bare.text == "CPU not measured, 30.0/64 GB free, memory pressure normal, thermal normal", "no number in its place")
    }

    // MARK: - The file

    /// Missing or unreadable: no samples
    @Test func missingOrBadFile() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            #expect(CPUHistory.read().isEmpty)
            try Data("not json".utf8).write(to: CPUHistory.url)
            #expect(CPUHistory.read().isEmpty)
            #expect(CPUHistory.record(.init(at: Self.base, seconds: 0.5, busy: 3)), "a bad file is replaced")
            #expect(CPUHistory.read().map(\.busy) == [3])
        }
    }

    /// The file keeps two minutes, in order, and skips a sample less than a second after the newest one (unless it
    /// measured longer)
    @Test func recordKeepsTwoMinutes() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            #expect(CPUHistory.record(.init(at: Self.base.addingTimeInterval(-200), seconds: 0.5, busy: 1)))
            #expect(CPUHistory.record(.init(at: Self.base.addingTimeInterval(-60), seconds: 0.5, busy: 2)))
            #expect(CPUHistory.record(.init(at: Self.base, seconds: 0.5, busy: 3)))
            #expect(CPUHistory.read().map(\.busy) == [2, 3], "the one from 200 s ago is dropped")
            #expect(!CPUHistory.record(.init(at: Self.base.addingTimeInterval(0.4), seconds: 0.5, busy: 4)), "too close")
            #expect(CPUHistory.record(.init(at: Self.base.addingTimeInterval(0.6), seconds: 10, busy: 5)), "measured longer")
            #expect(CPUHistory.record(.init(at: Self.base.addingTimeInterval(-30), seconds: 0.5, busy: 6)), "an older one comes in order")
            #expect(CPUHistory.read().map(\.busy) == [2, 6, 3, 5])
            #expect(CPUHistory.record(.init(at: Self.base.addingTimeInterval(-400), seconds: 0.5, busy: 8)), "the clock was set back")
            #expect(CPUHistory.read().map(\.busy) == [8], "what is far in its future is dropped")
            for i in 1...400 { CPUHistory.record(.init(at: Self.base.addingTimeInterval(Double(i) * 0.25), seconds: Double(i), busy: 7)) }
            #expect(CPUHistory.read().count == CPUHistory.most, "small: at most \(CPUHistory.most) samples")
            let size = try FileManager.default.attributesOfItem(atPath: CPUHistory.url.path)[.size] as? Int ?? 0
            #expect(size < 40_000)
        }
    }

    /// Another process is writing: the sample is not kept, and nothing waits
    @Test func busyWriterGivesUp() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            try Store.ensureDirectory()
            let fd = open(CPUHistory.lockURL.path, O_CREAT | O_RDWR, 0o644)
            #expect(fd >= 0)
            defer { close(fd) }
            #expect(flock(fd, LOCK_EX) == 0)
            #expect(!CPUHistory.record(.init(at: Self.base, seconds: 0.5, busy: 3)))
            flock(fd, LOCK_UN)
            #expect(CPUHistory.record(.init(at: Self.base, seconds: 0.5, busy: 3)))
        }
    }

    /// keep records the sample and fills the minute from the others; without a sample it changes nothing
    @Test func keepRecordsAndReads() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let bare = CPUHistory.keep(Self.machine(busy: nil), now: Self.base)
            #expect(bare.minute == nil && CPUHistory.read().isEmpty)

            let first = CPUHistory.keep(Self.machine(), now: Self.base)
            #expect(first.minute?.samples == 1 && first.minute?.efficiencyAvg == 2)
            #expect(CPUHistory.read() == [.init(at: Self.base, seconds: 0.5, busy: 6.6, efficiency: 2)])

            for s in Self.samples(9.5, now: Self.base.addingTimeInterval(65)) { CPUHistory.record(s) }
            let later = CPUHistory.keep(Self.machine(), now: Self.base.addingTimeInterval(65))
            #expect(later.minute.map { $0.samples > 20 && $0.covers } == true)
            #expect(later.cpuNearFull)
        }
    }

    /// The real sample goes into the history too
    @Test func sampledKeepsTheRealSample() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            let r = await Resources.sampled()
            let busy = try #require(r.busyCores)
            #expect(r.minute?.samples == 1)
            #expect(CPUHistory.read().map(\.busy) == [busy])
        }
    }

    // MARK: - The CPU time

    @Test func ticksSince() {
        let a = Resources.Ticks(busy: 100, total: 400, efficiencyBusy: 20, efficiencyTotal: 80)
        let b = Resources.Ticks(busy: 250, total: 600, efficiencyBusy: 60, efficiencyTotal: 120)
        #expect(b.since(a) == .init(busy: 0.75, efficiency: 1))
        #expect(a.since(b) == .init(busy: nil, efficiency: nil), "the counters went back (a restart)")
        #expect(a.since(a) == .init(busy: nil, efficiency: nil), "no time passed")
        let intel = Resources.Ticks(busy: 250, total: 600)
        #expect(intel.since(Resources.Ticks(busy: 100, total: 400)).efficiency == nil)

        var r = Self.machine(busy: nil, efficiency: nil)
        r.apply(b.since(a))
        #expect(r.busyCores == 7.5 && r.busyEfficiency == 2)
        var one = Resources(cores: 8, load1: 1, availableGB: 1, totalGB: 8, thermal: 0)
        one.apply(b.since(a))
        #expect(one.busyCores == 6 && one.busyEfficiency == nil, "no efficiency cores: nothing apart")
    }

    @Test func realTicksAndCores() {
        let t = Resources.Ticks.now()
        #expect(t.map { $0.total >= $0.busy && $0.efficiencyTotal <= $0.total } == true)
        // On Apple silicon the efficiency cores are found; a VM or an Intel Mac may have none
        if let e = Resources.Cores.efficiency {
            #expect(!e.isEmpty && e.count < ProcessInfo.processInfo.activeProcessorCount)
            #expect(Resources.current().efficiencyCores == e.count)
        } else {
            #expect(Resources.current().efficiencyCores == nil)
        }
    }

    /// The device tree's cluster types are used only when the E-cores are as many as hw.perflevel1 says
    @Test func efficiencyFromClusterTypes() {
        let m1max = [0: "E", 1: "E"].merging((2...9).map { ($0, "P") }, uniquingKeysWith: { a, _ in a })
        #expect(Resources.Cores.efficiency(m1max, expected: 2) == [0, 1])
        #expect(Resources.Cores.efficiency(m1max, expected: 4) == nil)
        #expect(Resources.Cores.efficiency([0: "P", 1: "P"], expected: 0) == nil)
    }

    /// The menu bar app's sample: the CPU time since its last refresh
    @Test func readingsMakeSamples() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let r = Self.machine(busy: nil, efficiency: nil)
        let a = CPUHistory.Reading(ticks: .init(busy: 100, total: 400, efficiencyBusy: 20, efficiencyTotal: 80), at: Self.base)
        let b = CPUHistory.Reading(ticks: .init(busy: 250, total: 600, efficiencyBusy: 60, efficiencyTotal: 120), at: Self.base.addingTimeInterval(10))
        #expect(b.sample(since: a, resources: r) == .init(at: b.at, seconds: 10, busy: 7.5, efficiency: 2))
        #expect(b.sample(since: nil, resources: r) == nil, "the first refresh has nothing to compare with")
        let old = CPUHistory.Reading(ticks: a.ticks, at: Self.base.addingTimeInterval(-120))
        #expect(b.sample(since: old, resources: r) == nil, "too long ago to speak for the last minute")
        #expect(a.sample(since: b, resources: r) == nil, "newer than this one")

        Store.$home.withValue(home) {
            let first = CPUHistory.note(since: nil)
            #expect(first != nil && CPUHistory.read().isEmpty)
            let earlier = first.map { CPUHistory.Reading(ticks: Resources.Ticks(busy: 0, total: 0), at: $0.at.addingTimeInterval(-5)) }
            let next = CPUHistory.note(since: earlier)
            #expect(next != nil)
            #expect(CPUHistory.read().count == 1)
        }
    }

    #if DEBUG
    @Test func fakeCPU() {
        #expect(FakeCPU.resources(env: [:]) == nil)
        #expect(FakeCPU.resources(env: ["XQ_FAKE_CPU": "busy"]) == nil)
        let plain = FakeCPU.resources(env: ["XQ_FAKE_CPU": "6.6"])
        #expect(plain?.busyCores == 6.6 && plain?.efficiencyCores == nil && plain?.busyEfficiency == nil)
        let split = FakeCPU.resources(env: ["XQ_FAKE_CPU": "6.6, 2/2"])
        #expect(split?.busyCores == 6.6 && split?.efficiencyCores == 2 && split?.busyEfficiency == 2)
    }
    #endif

    // MARK: - Where it is shown

    /// xq status: the minute next to the sample, and the facts under the machine line
    @Test func statusShowsTheMinute() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            for s in Self.samples(9.5, now: Date()) { CPUHistory.record(s) }
            var p = StatusProbes()
            p.cpu = { Self.machine() }
            p.processes = { ProcTable([]) }
            p.simulators = { [] }
            p.policy = { _, _ in .builtin }
            let snap = await StatusProbes.$current.withValue(p) { await Snapshot.take(sims: false) }
            #expect(snap.resources.cpuNearFull && snap.resources.efficiencyFull)
            let report = Format.report(snap)
            let lines = report.split(separator: "\n").map(String.init)
            #expect(lines[0].hasPrefix("Machine: CPU 6.6/10 cores in use now, ") && !lines[0].contains("load"), "\(report)")
            #expect(lines[1].hasPrefix("  warning: CPU near full for the last minute: "), "\(report)")
            #expect(lines[2].hasPrefix("  E-cores full for the last minute: 2.0/2"), "\(report)")
            #expect(CPUHistory.read().contains { $0.busy == 6.6 }, "the status's own sample is kept")

            // The MCP tool status: the same as values
            let status = XQMCP.status(snap, history: 0)
            let machine = try #require(status.json["machine"] as? [String: Any])
            #expect(machine["cpuNearFull"] as? Bool == true && machine["efficiencyFull"] as? Bool == true)
            #expect(machine["busyCores"] as? Double == 6.6 && (machine["busyCoresAvg"] as? Double ?? 0) > 9)
            #expect(machine["busyCoresPeak"] as? Double == 9.5 && (machine["cpuSamples"] as? Int ?? 0) > 20)
            #expect(machine["efficiencyCores"] as? Int == 2 && machine["busyEfficiencyCores"] as? Double == 2)
            #expect((machine["notes"] as? [String])?.count == 2)
            _ = try XQMCP.value(status.json)
            // xq status --json: the same keys in machine (StatusReport), and the same lines in notes
            let json = StatusReport(snap).machine
            #expect(json.notes == [String](lines[1...2]).map { String($0.dropFirst(2)) })
            #expect(json.load1 == 600 && !json.text.contains("load"), "load1 stays in the JSON, out of the text")
            #expect(json.busyCoresPeak == 9.5 && json.cpuSamples > 20 && json.cpuSeconds > 30 && json.busyEfficiencyAvg == 2)
            let decoded = try StatusReport.decoder.decode(StatusReport.self, from: Data(try StatusReport.text(StatusReport(snap)).utf8))
            #expect(decoded.machine == json)
            // Not sampled (a light snapshot): null, as in ctx.machine
            let light = StatusReport.object(StatusReport(await Snapshot.make(state: State(), config: Config(), procs: ProcTable([]),
                                                                             sims: [], resources: Resources.current())))
            let none = try #require(light["machine"] as? [String: Any])
            #expect(none["busyCoresAvg"] is NSNull && none["busyCoresPeak"] is NSNull && none["cpuSamples"] as? Int == 0)
            #expect(none["notes"] as? [String] == [] && none["cpuNearFull"] as? Bool == false)
        }
    }

    /// explain and ctx.machine: the minute as values and the same facts, next to the policy's answer
    @Test func explainAndCtx() async throws {
        var r = Self.machine()
        r.minute = CPUHistory.minute(Self.samples(9.5), now: Self.base, current: .init(at: Self.base, seconds: 0.5, busy: 6.6, efficiency: 2))
        var c = Config()
        c.policy = "agent"
        let ctx = Policy.context(job: nil, state: State(), procs: ProcTable([]), config: c, resources: r, builtin: nil)
        let machine = try #require(ctx["machine"] as? [String: Any])
        #expect(machine["busyCores"] as? Double == 6.6 && machine["load1"] as? Double == 600, "load1 stays in ctx")
        #expect(machine["busyCoresAvg"] as? Double == r.minute?.avg && machine["busyCoresPeak"] as? Double == 9.5)
        #expect(machine["cpuSamples"] as? Int == 31 && machine["cpuNearFull"] as? Bool == true)
        #expect(machine["efficiencyCores"] as? Int == 2 && machine["busyEfficiencyAvg"] as? Double == 2 && machine["efficiencyFull"] as? Bool == true)

        // Not sampled: nulls and false
        let bare = Policy.cpuMinute(Self.machine(busy: nil, efficiency: nil))
        #expect(bare["busyCoresAvg"] is NSNull && bare["cpuSamples"] as? Int == 0 && bare["cpuNearFull"] as? Bool == false)
        #expect(bare["busyEfficiencyCores"] is NSNull && bare["busyEfficiencyAvg"] is NSNull)

        let answer = try await XQMCP.explain(job: nil, state: State(), procs: ProcTable([]), config: c, resources: r)
        #expect(answer.text.contains("\nmachine: \(r.text)\n") && !r.text.contains("load"))
        #expect(answer.text.contains("\nwarning: CPU near full for the last minute: "))
        #expect(answer.text.contains("\nE-cores full for the last minute: "))
        #expect((answer.json["machine"] as? [String: Any])?["notes"] as? [String] == r.cpuNotes)
        _ = try XQMCP.value(answer.json)

        // The built-in rule still decides by the sample just now, not the minute
        var calm = r
        calm.minute = nil
        let a = Scheduler.builtinRule(for: nil, state: State(), procs: ProcTable([]), config: Config(), resources: r)
        let b = Scheduler.builtinRule(for: nil, state: State(), procs: ProcTable([]), config: Config(), resources: calm)
        #expect(a?.text == b?.text)
    }
}
