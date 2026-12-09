import Foundation
import MCP
import Testing
@testable import XQCore

/// Turns taken without a command (xq take, the MCP tools take and give)
@Suite struct TakeTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)

    var config: Config {
        var c = Config()
        c.maxSlots = 1
        c.rampSeconds = 0
        c.watch = ["xcodebuild"]
        return c
    }

    /// A take (#1) waiting for the process 300, and an ordinary job (#2) behind it
    func state() -> State {
        var s = State()
        s.jobs = [Job(id: 1, label: "MyApp in Xcode", cwd: "/w/MyApp", argv: [], wrapperPid: 300, sims: ["S1"]),
                  Job(id: 2, label: "Widgets build", cwd: "/w/Widgets", argv: ["xcodebuild"], wrapperPid: 301, sims: [])]
        s.nextId = 3
        return s
    }

    let sims = [Sim(udid: "S1", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: true)]

    func start(_ s: inout State, owner: Int32 = 200, minutes: Int = 30, now: Date) -> Turn.Result {
        Turn.advance(1, in: &s, procs: ProcTable([]), config: config, resources: Self.roomy, policy: nil, policyName: "cores",
                     sims: sims, take: .init(owner: owner, minutes: minutes), now: now)
    }

    /// Once it starts, the turn belongs to its owner, ends at its time limit, and holds its simulator and a slot
    @Test func startsForItsOwnerAndHoldsTheSlot() {
        let now = Date()
        var s = state()
        #expect(s.jobs[0].isTake && !s.jobs[1].isTake)
        guard case .started(let job) = start(&s, now: now) else { Issue.record("the take did not start"); return }
        #expect(job.phase == .running)
        #expect(job.wrapperPid == 200, "the owner holds it, not the waiter")
        #expect(job.until == now.addingTimeInterval(30 * 60))
        #expect(s.leases.map(\.udid) == ["S1"] && s.leases[0].jobId == 1)
        // A second look changes nothing
        #expect(start(&s, owner: 999, now: now.addingTimeInterval(5)) == .started(job))

        let procs = ProcTable([Proc(pid: 200, ppid: 1, args: "zsh"), Proc(pid: 301, ppid: 1, args: "xq run")])
        guard case .full? = Scheduler.blocker(for: 2, state: s, procs: procs, config: config, resources: { Self.roomy }, now: now) else {
            Issue.record("a job started beside a take with maxSlots 1"); return
        }
    }

    /// Ended by tidy: at its time limit (with its simulators), or when its owner is gone
    @Test func endsAtItsTimeLimitOrWithItsOwner() {
        let now = Date()
        var s = state()
        _ = start(&s, minutes: 10, now: now)
        let alive = ProcTable([Proc(pid: 200, ppid: 1, args: "zsh"), Proc(pid: 301, ppid: 1, args: "xq run")],
                              taken: now.addingTimeInterval(60))
        var early = s
        #expect(Scheduler.tidy(&early, procs: alive, now: now.addingTimeInterval(9 * 60)).isEmpty)
        #expect(early.jobs.count == 2)

        var late = s
        #expect(Scheduler.tidy(&late, procs: alive, now: now.addingTimeInterval(10 * 60)).map(\.id) == [1])
        #expect(late.jobs.map(\.id) == [2])
        #expect(late.leases.isEmpty, "its simulator is returned")
        #expect(late.history.last?.status == Format.timeRanOut)
        #expect(Format.status(Format.timeRanOut) == "ran out of time")

        var orphan = s
        let ownerGone = ProcTable([Proc(pid: 301, ppid: 1, args: "xq run")], taken: now.addingTimeInterval(60))
        #expect(Scheduler.tidy(&orphan, procs: ownerGone, now: now.addingTimeInterval(60)).map(\.id) == [1])
        #expect(orphan.history.last?.status == 0, "a take ends normally with its owner")
    }

    /// Commands under the owner are inside the turn: an xq run there starts at once, and an xcodebuild there is not
    /// counted again as running outside xq
    @Test func commandsUnderTheOwnerAreInside() {
        let now = Date()
        var s = state()
        s.jobs.removeLast()
        _ = start(&s, now: now)
        let procs = ProcTable([
            Proc(pid: 200, ppid: 1, args: "zsh"),
            Proc(pid: 210, ppid: 200, args: "xq run -- xcodebuild"),
            Proc(pid: 220, ppid: 210, args: "/usr/bin/xcodebuild -scheme MyApp build"),
            Proc(pid: 400, ppid: 1, args: "zsh"),
            Proc(pid: 410, ppid: 400, args: "/usr/bin/xcodebuild -scheme Widgets build"),
        ])
        #expect(Turn.enclosing(210, state: s, procs: procs)?.id == 1)
        #expect(Turn.enclosing(410, state: s, procs: procs) == nil)
        let foreign = procs.foreign(watch: config.watch, managedRoots: Scheduler.managedRoots(s), waiters: s.jobs.map(\.wrapperPid))
        #expect(foreign.map(\.pid) == [410])
        // A take that still waits is not a turn yet
        var waiting = state()
        waiting.jobs.removeLast()
        #expect(Turn.enclosing(210, state: waiting, procs: procs) == nil)
        #expect(Turn.takes(owner: 200, waiter: 300, in: waiting).map(\.id) == [1])
        #expect(Turn.takes(owner: 200, waiter: 300, in: s).map(\.id) == [1])
        #expect(Turn.takes(owner: 201, waiter: 300, in: s).isEmpty)
    }

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-take-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Ignore xcodebuild running on this Mac outside the test
        try Data(#"{"watch": ["no-such-process"], "rampSeconds": 0}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    /// Cancel takes a turn back without signalling its owner (a shell or an agent), and give refuses a job with a command
    @Test func cancelAndGiveNeverSignal() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { sleeper.terminate() }
        let owner = sleeper.processIdentifier
        try Store.$home.withValue(home) {
            try Store.update { s in
                s.jobs = [Job(id: 1, label: "a", cwd: "/w/a", argv: [], wrapperPid: owner, sims: []),
                          Job(id: 2, label: "b", cwd: "/w/b", argv: [], wrapperPid: owner, sims: []),
                          Job(id: 3, label: "c", cwd: "/w/c", argv: ["x"], wrapperPid: getpid(), sims: [])]
                Scheduler.start(1, in: &s, sims: [])
                Scheduler.start(2, in: &s, sims: [])
            }
            try Control.cancel(1, by: "test")
            #expect(try Turn.give(2, by: "test").id == 2)
            #expect(Store.readState().jobs.map(\.id) == [3])
            #expect(Store.readState().history.map(\.status) == [nil, 0])
            #expect(throws: XQError.self) { try Turn.give(3, by: "test") }
            #expect(throws: XQError.self) { try Turn.give(9, by: "test") }
        }
        #expect(sleeper.isRunning, "the owner was signalled")
    }

    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// The MCP tools: take waits in the queue and then holds the turn for the agent; taking again returns it; give ends it
    @Test func mcpTakeAndGive() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            // Something else runs first: the take waits, keeps its place, and says why
            try Store.update { s in
                s.jobs = [Job(id: 1, label: "Widgets build", cwd: "/w/Widgets", argv: ["x"], wrapperPid: getpid(), sims: [])]
                s.nextId = 2
                Scheduler.start(1, in: &s, sims: [])
            }
            try Store.setConfigValue("maxSlots", 1)
            let waiting = await XQMCP.call("take", ["label": "MyApp in Xcode", "wait": 0])
            #expect(waiting.isError != true, "\(text(waiting))")
            #expect(text(waiting).contains("#2 MyApp in Xcode waits") && text(waiting).contains("call take again"), "\(text(waiting))")
            #expect(Store.readState().waiting.map(\.id) == [2])

            try Store.update { s in Scheduler.finish(1, status: 0, in: &s) }
            let taken = await XQMCP.call("take", ["wait": 10])
            #expect(text(taken).hasPrefix("You hold the turn: #2 MyApp in Xcode"), "\(text(taken))")
            let job = Store.readState().jobs.first
            #expect(job?.phase == .running && job?.wrapperPid == Turn.agentOwner && job?.until != nil)

            let again = await XQMCP.call("take", [:])
            #expect(text(again).hasPrefix("You already hold the turn: #2"), "\(text(again))")
            #expect(Store.readState().jobs.count == 1)

            let status = await XQMCP.call("status", ["simulators": false])
            #expect(text(status).contains("a turn taken without a command"), "\(text(status))")

            // Someone else's turn is not given back
            try Store.update { s in s.jobs.append(Job(id: 9, label: "other", cwd: "/w/o", argv: [], wrapperPid: 1, sims: [])) }
            #expect(await XQMCP.call("give", ["job": 9]).isError == true)
            try Store.update { s in s.jobs.removeAll { $0.id == 9 } }

            let given = await XQMCP.call("give", [:])
            #expect(text(given) == "gave back #2 MyApp in Xcode", "\(text(given))")
            #expect(Store.readState().jobs.isEmpty)
            let none = await XQMCP.call("give", [:])
            #expect(none.isError == true)
        }
    }

    /// The guide every agent gets (xq guide, the MCP tool guide) names the tools it tells them to use
    @Test func guideCoversTheWorkflow() async {
        let g = AgentGuide.text
        for word in ["xq run", "take", "give", "sim_take", "explain", "--owner", "xq wait"] { #expect(g.contains(word), "\(word)") }
        #expect(!g.contains("\u{2026}"))
        #expect(!g.lowercased().contains("claude"), "the guide is for any agent")
        let names = Set(XQMCP.tools.map(\.name))
        for tool in ["status", "take", "give", "explain", "admit", "sim_take", "sim_give", "policy_use", "config_use"] {
            #expect(names.contains(tool) && g.contains(tool), "\(tool)")
        }
        let r = await XQMCP.call("guide", [:])
        #expect(r.isError != true && text(r) == g)
    }
}
