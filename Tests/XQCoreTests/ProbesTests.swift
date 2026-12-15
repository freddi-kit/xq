import Foundation
import MCP
import os
import Testing
@testable import XQCore

/// XQCore.Probes (VersionTests has a Probes of its own)
typealias StatusProbes = XQCore.Probes

/// A status on a very busy Mac: every probe (the CPU sample, ps, simctl, a policy script, the lock of the state) has a
/// time limit, the last list of simulators is kept, and what gave no answer in time is said so. No test waits for
/// real slowness: a probe that never answers sleeps for a day (or waits for a gate), and the limits are short
@Suite struct ProbesTests {
    static let ios27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
    static let phone = Sim(udid: "AAAA0001-XQ", name: "iPhone 17e", runtime: ios27, booted: true)
    static let pad = Sim(udid: "BBBB0001-XQ", name: "iPad Pro 11-inch (M5)", runtime: ios27, booted: false)
    static let measured = Resources(cores: 10, load1: 600, availableGB: 30, totalGB: 64, thermal: 0, busyCores: 3)

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-probes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("policies"), withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"], "rampSeconds": 0}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    /// A probe that never answers, as on a Mac too busy to run ps or simctl; it ends when cancelled
    static func never<T: Sendable>(_ value: T) -> @Sendable () async -> T {
        {
            try? await Task.sleep(for: .seconds(86_400))
            return value
        }
    }

    /// Probes that answer at once with these values, except the stuck ones. The stuck ones (and the lock, if listed)
    /// get the short limit; the others a long one, so that a busy test machine never makes them late
    static func probes(stuck: Set<StatusProbes.Probe> = [], procs: ProcTable = ProcTable([]), sims: [Sim] = [phone],
                       limit: Duration = .milliseconds(300)) -> StatusProbes {
        var p = StatusProbes()
        p.cpu = stuck.contains(.cpu) ? never(measured) : { measured }
        p.processes = stuck.contains(.processes) ? never(procs) : { procs }
        p.simulators = stuck.contains(.simulators) ? never(sims) : { sims }
        if stuck.contains(.policy) {
            p.policy = { _, _ in
                try? await Task.sleep(for: .seconds(86_400))
                return .builtin
            }
        } else {
            p.policy = { _, _ in .builtin }
        }
        p.limits = StatusProbes.Limits(all: .seconds(60))
        for probe in stuck {
            switch probe {
            case .cpu: p.limits.cpu = limit
            case .processes: p.limits.processes = limit
            case .simulators: p.limits.simulators = limit
            case .policy: p.limits.policy = limit
            case .lock: p.limits.lock = limit
            }
        }
        return p
    }

    /// Job 1 runs (its xq run is this test), job 2 waits and its xq run is gone
    func twoJobs() throws {
        try Store.update { s in
            s.jobs = [Job(id: 1, label: "MyApp build", cwd: "/w/MyApp", argv: ["xcodebuild"], wrapperPid: getpid(), sims: []),
                      Job(id: 2, label: "Widgets test", cwd: "/w/Widgets", argv: ["xcodebuild"], wrapperPid: 999_999, sims: [])]
            s.nextId = 3
            Scheduler.start(1, in: &s, sims: [])
        }
    }

    // MARK: - TimeLimit

    @Test func timeLimitReturnsTheAnswer() async {
        #expect(await TimeLimit.run(.seconds(60)) { 42 } == 42)
        #expect(await TimeLimit.run(nil) { 7 } == 7)
        #expect(await TimeLimit.leaving(.seconds(60)) { "done" } == "done")
    }

    @Test func timeLimitGivesUpOnWorkThatNeverEnds() async {
        let start = ContinuousClock.now
        #expect(await TimeLimit.run(.milliseconds(100), Self.never(1)) == nil)
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    /// Work that ignores cancellation is not waited for beyond the limit and the grace
    @Test func timeLimitDoesNotWaitForWorkThatIgnoresCancellation() async {
        let held = OSAllocatedUnfairLock<CheckedContinuation<Int, Never>?>(initialState: nil)
        let start = ContinuousClock.now
        let r = await TimeLimit.run(.milliseconds(100), grace: .milliseconds(100)) {
            await withCheckedContinuation { c in held.withLock { $0 = c } }
        }
        #expect(r == nil)
        #expect(ContinuousClock.now - start < .seconds(30))
        // Let it end
        while true {
            if let c = held.withLock({ h in defer { h = nil }; return h }) {
                c.resume(returning: 0)
                break
            }
            await Task.yield()
        }
    }

    /// A command that outlives its limit is ended, not left running
    @Test func timeLimitEndsTheCommand() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("pid")
        // A Mac too busy to start the shell within the limit gets a longer one
        for seconds in [2, 10, 30] where !FileManager.default.fileExists(atPath: pidFile.path) {
            let r = await TimeLimit.run(.seconds(seconds)) {
                await Shell.run("/bin/sh", ["-c", "echo $$ > '\(pidFile.path)'; exec /bin/sleep 86400"])
            }
            #expect(r == nil)
        }
        let text = try String(contentsOf: pidFile, encoding: .utf8)
        let pid = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        // Killed and reaped: the kernel no longer knows the pid
        let deadline = ContinuousClock.now + .seconds(20)
        while kill(pid, 0) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "sleep \(pid) still runs")
    }

    /// A ps that hangs is not started again by every status that runs out of time: they wait for the one running,
    /// give up at their own limit without waiting for it, and the next run starts only after it ends
    @Test func oneRunAtATime() async throws {
        actor Gate {
            var starts = 0
            var open = false
            func start() { starts += 1 }
            func release() { open = true }
        }
        let gate = Gate()
        let once = OneAtATime<Int> {
            await gate.start()
            while await !gate.open { try? await Task.sleep(for: .milliseconds(10)) }
            return await gate.starts
        }
        // Five asks that run out of time while the first run hangs: one run, and each gives up at its limit. The grace
        // is long, so that an ask that kept waiting after it was cancelled would take 30 s, not a little more than
        // 0.2 s (a slow CI machine only adds a second or two)
        let clock = ContinuousClock()
        let took = await clock.measure {
            await withTaskGroup(of: Int?.self) { group in
                for _ in 0..<5 {
                    group.addTask { await TimeLimit.run(.milliseconds(200), grace: .seconds(30)) { await once.value(cancelled: -1) } }
                }
                for await r in group { #expect(r == nil) }
            }
        }
        #expect(await gate.starts == 1)
        #expect(took < .seconds(15), "a cancelled ask waited for the run: \(took)")
        #expect(once.running)

        // One that joins the hanging run gets its answer when it ends; the next ask starts a new run
        async let joined = once.value(cancelled: -1)
        try await Task.sleep(for: .milliseconds(100))
        await gate.release()
        #expect(await joined == 1)
        #expect(await once.value(cancelled: -1) == 2)
        #expect(!once.running)

        // Cancelled before it asks: no run, the cancelled value
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await once.value(cancelled: -1)
        }
        #expect(await early.value == -1)
        #expect(await gate.starts == 2)
    }

    #if DEBUG
    /// XQ_FAKE_STUCK and XQ_FAKE_LIMIT, for demos and the command-line tests
    @Test func fakeStuckProbes() async {
        let p = FakeStuck.apply(to: StatusProbes(), env: ["XQ_FAKE_STUCK": "cpu, processes,simulators,policy", "XQ_FAKE_LIMIT": "0.25"])
        #expect(p.limits == StatusProbes.Limits(all: .milliseconds(250)))
        #expect(await TimeLimit.run(.milliseconds(100), p.cpu) == nil)
        #expect(await TimeLimit.run(.milliseconds(100), p.processes) == nil)
        #expect(await TimeLimit.run(.milliseconds(100), p.simulators) == nil)
        let policy = p.policy
        #expect(await TimeLimit.run(.milliseconds(100)) { await policy(Config(), [:]) } == nil)
        #expect(FakeStuck.apply(to: StatusProbes(), env: [:]).limits == StatusProbes.Limits())
    }
    #endif

    // MARK: - The kept list of simulators

    @Test func simCacheKeepsTheNewestList() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            #expect(SimCache.read() == nil)
            let t = Date()
            #expect(SimCache.store([Self.phone], at: t))
            let kept = try #require(SimCache.read())
            #expect(kept.sims == [Self.phone])
            #expect(abs(kept.at.timeIntervalSince(t)) < 0.01)
            #expect(SimCache.url.deletingLastPathComponent().standardizedFileURL == home.standardizedFileURL, "in the state folder")

            #expect(!SimCache.store([Self.pad], at: t.addingTimeInterval(-10)), "an older list never replaces a newer one")
            #expect(!SimCache.store([], at: t.addingTimeInterval(10)), "an empty list is not kept")
            #expect(SimCache.read()?.sims == [Self.phone])
            #expect(SimCache.store([Self.pad, Self.phone], at: t.addingTimeInterval(10)))
            #expect(SimCache.read()?.sims == [Self.pad, Self.phone])

            // Another xq is writing one: this one is dropped rather than waited for
            let fd = open(SimCache.lockURL.path, O_CREAT | O_RDWR, 0o644)
            #expect(fd >= 0 && flock(fd, LOCK_EX) == 0)
            #expect(!SimCache.store([Self.phone], at: t.addingTimeInterval(20)))
            flock(fd, LOCK_UN)
            close(fd)
            #expect(SimCache.store([Self.phone], at: t.addingTimeInterval(20)))

            // A file that cannot be read counts as no list
            try Data("not json".utf8).write(to: SimCache.url)
            #expect(SimCache.read() == nil)
        }
    }

    // MARK: - The lock of the state

    @Test func lockThatIsNotFreeInTime() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try twoJobs()
            let fd = open(Store.lockURL.path, O_CREAT | O_RDWR, 0o644)
            #expect(fd >= 0 && flock(fd, LOCK_EX) == 0)
            #expect(try await Store.update(within: .milliseconds(100)) { _ in 1 } == nil)

            // A status shows the state as it is, not tidied, and says so
            let procs = ProcTable([Proc(pid: getpid(), ppid: 1, args: "xq run")])
            let snap = await StatusProbes.$current.withValue(Self.probes(stuck: [.lock], procs: procs)) { await Snapshot.take(sims: false) }
            #expect(snap.late == [.lock])
            #expect(snap.state.jobs.map(\.id) == [1, 2])

            flock(fd, LOCK_UN)
            close(fd)
            #expect(try await Store.update(within: .seconds(60)) { _ in 1 } == 1)
            #expect(try await Store.update(within: nil) { _ in 2 } == 2)
        }
    }

    // MARK: - Snapshot.take

    /// ps, simctl and the CPU sample never answer: the status still comes, says what it does not know, shows the kept
    /// list of simulators with its age, and drops no job
    @Test func statusWhenProbesNeverAnswer() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try twoJobs()
            let keptAt = Date().addingTimeInterval(-42)
            #expect(SimCache.store([Self.phone, Self.pad], at: keptAt))
            let start = ContinuousClock.now
            let snap = await StatusProbes.$current.withValue(Self.probes(stuck: [.cpu, .processes, .simulators])) { await Snapshot.take() }
            #expect(ContinuousClock.now - start < .seconds(30))

            #expect(snap.late == [.cpu, .processes, .simulators])
            #expect(snap.state.jobs.map(\.id) == [1, 2], "no table from ps: nothing is known to be dead, so nothing is dropped")
            #expect(snap.sims == [Self.phone, Self.pad])
            #expect(snap.simsAsOf.map { abs($0.timeIntervalSince(keptAt)) < 0.01 } == true)
            #expect(!snap.idle)
            #expect(snap.resources.busyCores == nil)
            #expect(snap.machineText == snap.resources.text(cpu: "CPU unknown (took too long)"), "\(snap.machineText)")
            #expect(snap.machineText.contains(" GB free, memory pressure ") && !snap.machineText.contains("load"), "no number in its place")
            #expect(snap.roomText == "room for one more: unknown (ps took too long)")
            #expect(!snap.room.fits)
            let report = Format.report(snap)
            #expect(report.hasPrefix("Machine: CPU unknown (took too long), "), "\(report)")
            #expect(report.contains("\nRunning outside xq: unknown (ps took too long)\n"), "\(report)")
            let age = Format.since(keptAt, now: snap.taken)
            #expect(report.contains("\nSimulators (as of \(age) ago, simctl took too long):\n  iPhone 17e"), "\(report)")
            #expect(SimCache.read()?.at == snap.simsAsOf, "the kept list stays as it was")

            // Nothing kept yet: the status says the simulators are unknown
            try FileManager.default.removeItem(at: SimCache.url)
            let none = await StatusProbes.$current.withValue(Self.probes(stuck: [.simulators])) { await Snapshot.take() }
            #expect(none.sims.isEmpty && none.simsAsOf == nil)
            #expect(Format.report(none).contains("\nSimulators: unknown (simctl took too long)"))
        }
    }

    /// Every probe answers: its answers are used, the dead job is tidied, and the list of simulators is kept
    @Test func statusWhenProbesAnswer() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try twoJobs()
            let procs = ProcTable([Proc(pid: getpid(), ppid: 1, args: "xq run")])
            let before = Date()
            let snap = await StatusProbes.$current.withValue(Self.probes(procs: procs, sims: [Self.pad])) { await Snapshot.take() }
            #expect(snap.late.isEmpty && snap.skipped.isEmpty)
            #expect(snap.state.jobs.map(\.id) == [1], "the job whose xq run is gone was tidied")
            #expect(snap.resources.busyCores == 3)
            #expect(snap.sims == [Self.pad] && snap.simsAsOf == nil && snap.simsNote == nil)
            // The sample joins the last minute of samples (CPUHistory): here it is the only one
            #expect(snap.resources.minute?.samples == 1)
            #expect(snap.machineText == "CPU 3.0/10 cores in use (one sample: no others from the last minute), "
                    + Self.measured.text.replacingOccurrences(of: "CPU 3.0/10 cores in use, ", with: ""))
            let kept = try #require(SimCache.read())
            #expect(kept.sims == [Self.pad] && kept.at >= before.addingTimeInterval(-1))
        }
    }

    /// unlimited (xq wait, xq sim tidy): no time limit, so slow answers are waited for, and the kept list is
    /// neither read nor written
    @Test func unlimitedWaitsForRealAnswers() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        await Store.$home.withValue(home) {
            var p = Self.probes(sims: [Self.pad])
            p.limits = StatusProbes.Limits(all: .nanoseconds(1))
            p.simulators = {
                try? await Task.sleep(for: .milliseconds(50))
                return [Self.pad]
            }
            p.processes = {
                try? await Task.sleep(for: .milliseconds(50))
                return ProcTable([Proc(pid: getpid(), ppid: 1, args: "xq")])
            }
            let snap = await StatusProbes.$current.withValue(p) { await Snapshot.take(unlimited: true) }
            #expect(snap.late.isEmpty)
            #expect(snap.sims == [Self.pad] && snap.procs.procs.count == 1)
            #expect(SimCache.read() == nil)

            // The same probes with their limits: too slow
            let limited = await StatusProbes.$current.withValue(p) { await Snapshot.take() }
            #expect(limited.late.isSuperset(of: [.processes, .simulators]))
        }
    }

    /// --fast asks neither the CPU sample, simctl nor the policy: the kept list is shown with its age
    @Test func fastSkipsTheSlowProbes() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        await Store.$home.withValue(home) {
            var p = Self.probes()
            p.cpu = { Issue.record("the CPU was sampled"); return Self.measured }
            p.simulators = { Issue.record("simctl was asked"); return [] }
            p.policy = { _, _ in Issue.record("the policy was asked"); return .builtin }
            let bare = await StatusProbes.$current.withValue(p) { await Snapshot.take(fast: true) }
            #expect(bare.late.isEmpty && bare.skipped == [.cpu, .simulators, .policy])
            #expect(bare.resources.busyCores == nil && bare.machineText.hasPrefix("CPU not sampled (fast), "), "\(bare.machineText)")
            #expect(Format.report(bare).contains("\nSimulators: not listed"))

            let keptAt = Date().addingTimeInterval(-90)
            #expect(SimCache.store([Self.phone], at: keptAt))
            let snap = await StatusProbes.$current.withValue(p) { await Snapshot.take(fast: true) }
            #expect(snap.sims == [Self.phone])
            #expect(snap.simsNote == "as of \(Format.since(keptAt, now: snap.taken)) ago")
            #expect(Format.report(snap).contains("\nSimulators (as of 1 min"), "\(Format.report(snap))")
        }
    }

    // MARK: - A policy script that never answers

    /// For display, the built-in rule is shown and the status says why. The script cannot be stopped, so it is not
    /// asked again while it still runs
    @Test func policyThatNeverAnswers() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Data("function decide(ctx) { return true }".utf8).write(to: home.appendingPathComponent("policies/gate.js"))
        try Data(#"{"watch": ["no-such-process"], "policy": "gate"}"#.utf8).write(to: home.appendingPathComponent("config.json"))
        let asked = OSAllocatedUnfairLock(initialState: 0)
        try await Store.$home.withValue(home) {
            try twoJobs()
            var p = Self.probes(stuck: [.policy], procs: ProcTable([Proc(pid: getpid(), ppid: 1, args: "xq run"), Proc(pid: 999_999, ppid: 1, args: "xq run")]),
                                limit: .milliseconds(200))
            p.policy = { _, _ in
                asked.withLock { $0 += 1 }
                try? await Task.sleep(for: .seconds(86_400))
                return .builtin
            }
            let snap = await StatusProbes.$current.withValue(p) { await Snapshot.take(sims: false) }
            #expect(snap.late == [.policy])
            #expect(snap.policy == .failed("no answer within 0.2 s"))
            #expect(snap.roomText.hasPrefix("policy failed: no answer within 0.2 s (using the built-in rule)"), "\(snap.roomText)")

            p.limits.policy = .seconds(60)
            let again = await StatusProbes.$current.withValue(p) { await Snapshot.take(sims: false) }
            #expect(again.late == [.policy])
            #expect(asked.withLock { $0 } == 1, "not asked again while it still runs")
        }
    }

    /// The script that ran out of time ends at last: it is asked again
    @Test func policyStragglerIsAskedAgainOnceItEnds() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Data("function decide(ctx) { return true }".utf8).write(to: home.appendingPathComponent("policies/gate.js"))
        var c = Config()
        c.policy = "gate"
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        try await Store.$home.withValue(home) {
            let key = try #require(Policy.url(c)?.path)
            let slow: @Sendable (Config, [String: Any]) async -> Policy.Outcome = { _, _ in
                for await _ in gate {}
                return .builtin
            }
            #expect(await Policy.decide(config: c, context: [:], within: .milliseconds(100), ask: slow) == nil)
            #expect(Policy.stragglers.withLock { $0[key] } == 1)
            #expect(await Policy.decide(config: c, context: [:], within: .seconds(60), ask: { _, _ in .builtin }) == nil)

            open.finish()
            let deadline = ContinuousClock.now + .seconds(20)
            while Policy.stragglers.withLock({ $0[key, default: 0] }) > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await Policy.decide(config: c, context: [:], within: .seconds(60), ask: { _, _ in .decided(.init(allow: true, reason: "")) })
                    == .decided(.init(allow: true, reason: "")))
            // No limit: asked and waited for
            #expect(await Policy.decide(config: c, context: [:], within: nil, ask: { _, _ in .builtin }) == .builtin)
        }
    }

    // MARK: - The MCP tools status and sim_list

    @Test func mcpSaysWhatIsLate() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            let keptAt = Date().addingTimeInterval(-42)
            #expect(SimCache.store([Self.phone], at: keptAt))
            let stuck = Self.probes(stuck: [.cpu, .processes, .simulators])
            let status = try await StatusProbes.$current.withValue(stuck) { try await XQMCP.run("status", .init([:])) }
            #expect(status.json["late"] as? [String] == ["cpu", "processes", "simulators"])
            #expect(status.json["simulatorsAsOf"] as? String != nil)
            #expect(((status.json["machine"] as? [String: Any])?["text"] as? String)?.hasPrefix("CPU unknown (took too long)") == true)
            #expect(status.text.contains("Running outside xq: unknown (ps took too long)"), "\(status.text)")

            let list = try await StatusProbes.$current.withValue(stuck) { try await XQMCP.run("sim_list", .init([:])) }
            #expect(list.text.hasPrefix("simulators: as of "), "\(list.text)")
            #expect(list.text.contains("simctl took too long\nprocesses: unknown (ps took too long)\n"), "\(list.text)")
            #expect(list.json["late"] as? [String] == ["processes", "simulators"])

            let fast = try await StatusProbes.$current.withValue(Self.probes()) { try await XQMCP.run("status", .init(["fast": .bool(true)])) }
            #expect(fast.json["late"] as? [String] == [])
            #expect(fast.json["simulatorsAsOf"] as? String != nil)

            let fresh = try await StatusProbes.$current.withValue(Self.probes()) { try await XQMCP.run("status", .init([:])) }
            #expect(fresh.json["late"] as? [String] == [] && fresh.json["simulatorsAsOf"] == nil)
        }
    }

    @Test func limitsAsText() {
        #expect(Format.seconds(.seconds(4)) == "4 s")
        #expect(Format.seconds(.milliseconds(500)) == "0.5 s")
    }
}

/// xq status and xq sim list as a person runs them, with probes that never answer (XQ_FAKE_STUCK, debug builds)
@Suite struct CLIProbeTests {
    @Test func statusComesWhenProbesNeverAnswer() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        // Lists the simulators once, so there is a kept list
        let first = try await cli.run(["sim", "list"])
        #expect(first.status == 0, "\(first.err)")

        let stuck = ["XQ_FAKE_STUCK": "cpu,processes,simulators", "XQ_FAKE_LIMIT": "0.5"]
        let status = try await cli.run(["status"], env: stuck)
        #expect(status.status == 0, "\(status.err)")
        #expect(status.out.hasPrefix("Machine: CPU unknown (took too long), "), "\(status.out)")
        #expect(status.out.contains("  room for one more: unknown (ps took too long)\n"), "\(status.out)")
        #expect(status.out.contains("\nSimulators (as of ") && status.out.contains(", simctl took too long):\n  iPad Pro 11-inch (M5)"),
                "\(status.out)")

        // --json: the same, as keys (stdout stays one JSON object)
        let json = try await cli.run(["status", "--json"], env: stuck)
        #expect(json.status == 0, "\(json.err)")
        let report = try StatusReport.decoder.decode(StatusReport.self, from: Data(json.out.utf8))
        #expect(report.late == ["cpu", "processes", "simulators"] && report.simulatorsAsOf != nil && report.schema == 1)
        #expect(report.machine.text.hasPrefix("CPU unknown (took too long), ") && report.machine.busyCores == nil)
        #expect(report.room.fits == false && report.room.text == "room for one more: unknown (ps took too long)")
        #expect(report.simulators?.isEmpty == false, "the kept list")
        let listJSON = try await cli.run(["sim", "list", "--json"], env: stuck)
        #expect(listJSON.status == 0 && listJSON.err.contains("[xq] simulators: as of "), "\(listJSON.err)")
        let sims = try StatusReport.decoder.decode(SimListReport.self, from: Data(listJSON.out.utf8))
        #expect(sims.late.contains("processes") && sims.late.contains("simulators") && sims.simulatorsAsOf != nil && !sims.simulators.isEmpty)

        let list = try await cli.run(["sim", "list"], env: stuck)
        #expect(list.status == 0)
        #expect(list.err.contains("[xq] simulators: as of ") && list.err.contains("[xq] processes: unknown (ps took too long)"), "\(list.err)")
        #expect(list.out.contains("iPhone 17e (iOS 27.0) AAAA1111"), "the kept list, on stdout as usual")

        let fast = try await cli.run(["status", "--fast"])
        #expect(fast.status == 0)
        #expect(fast.out.hasPrefix("Machine: CPU not sampled (fast), "), "\(fast.out)")
        #expect(fast.out.contains("\nSimulators (as of "), "\(fast.out)")
    }
}
