import Foundation
import MCP
import Testing
@testable import XQCore

/// The MCP tools' answers built in this process: the JSON shapes, the policy answers, the arguments, and refusals
/// that need no simulator list
@Suite struct MCPAnswerTests {
    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)
    static let ios27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-mcp-more-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("policies"), withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"], "rampSeconds": 0}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// status as JSON: jobs of every kind, programs outside xq, simulators with their loans and lines, recent jobs,
    /// and a note when xq was reinstalled
    @Test func statusShapes() async throws {
        let now = Date()
        let xcode = Xcode(app: "/Applications/Xcode-beta.app", version: "27.1", build: "27B1", source: "test")
        let lent = Sim(udid: "FFFF0001-XQ", name: "iPhone 17e", runtime: Self.ios27, booted: true)
        let used = Sim(udid: "FFFF0002-XQ", name: "iPad mini", runtime: Self.ios27, booted: true)
        let waited = Sim(udid: "FFFF0003-XQ", name: "iPhone Air", runtime: Self.ios27, booted: false)
        var s = State()
        var build = Job(id: 1, label: "MyApp test", cwd: "/w/MyApp", argv: ["xcodebuild", "test"], wrapperPid: 101, sims: [lent.udid],
                        xcode: xcode, created: now.addingTimeInterval(-200))
        var usage = Usage()
        usage.add(cores: 2, gb: 4)
        build.usage = usage
        build.notes = [Job.Note("simHeld", "iPhone 17e is already yours")]
        build.allSims = true
        var turn = Job(id: 2, label: "Widgets in Xcode", cwd: "/w/Widgets", argv: [], wrapperPid: 300, sims: [])
        turn.agentTake = true
        var queued = Job(id: 3, label: "Sketchbook in Xcode", cwd: "/w/Sketchbook", argv: [], wrapperPid: 400, sims: [])
        queued.agentTake = true
        s.jobs = [build, turn, queued]
        s.nextId = 4
        Scheduler.start(1, in: &s, sims: [lent], now: now.addingTimeInterval(-120))
        Scheduler.start(2, in: &s, sims: [], now: now.addingTimeInterval(-60))
        s.jobs[1].inside = [310]
        s.jobs[1].until = now.addingTimeInterval(600)
        s.leases = [Lease(udid: lent.udid, name: lent.name, label: "MyApp test", jobId: 1, until: now.addingTimeInterval(300),
                          since: now.addingTimeInterval(-120), ownerPid: 50, id: 12, agent: true)]
        s.simWaits = [SimWait(id: 7, udid: waited.udid, name: waited.name, label: "recording", waiter: 500, owner: nil, minutes: 5,
                              since: now.addingTimeInterval(-10))]
        s.history = [Done(id: 0, label: "old", project: "MyApp", status: nil, started: nil, ended: now.addingTimeInterval(-600)),
                     Done(id: 9, label: "new", project: "Widgets", status: 1, started: now.addingTimeInterval(-90), ended: now,
                          xcode: "Xcode 27.0", avgCores: 1.5, peakGB: 2, policy: "agent (admitted)")]
        let procs = ProcTable([
            Proc(pid: 101, ppid: 1, args: "xq run"),
            Proc(pid: 310, ppid: 300, args: "xq run"),
            Proc(pid: 900, ppid: 1, args: "/usr/bin/xcodebuild -destination id=\(used.udid) test", elapsed: 15),
        ])
        var c = Config()
        c.jobCores = 4
        c.jobGB = 6
        c.reserveGB = 4
        let snap = await Snapshot.make(state: s, config: c, procs: procs, sims: [lent, used, waited], resources: Self.roomy,
                                       evaluatePolicy: false, now: now)

        let answer = XQMCP.status(snap, history: 5, installed: "9.9.9", now: now)
        #expect(answer.text.hasPrefix("xq \(XQVersion.current) (MCP server), but xq was reinstalled since it started (now 9.9.9): restart the MCP server\nMachine:"))
        let json = answer.json
        #expect(json["restartNeeded"] as? Bool == true && json["installedVersion"] as? String == "9.9.9")
        #expect((json["machine"] as? [String: Any])?["thermal"] as? String == "normal")
        #expect((json["machine"] as? [String: Any])?["busyCores"] is NSNull)

        let running = try #require(json["running"] as? [[String: Any]])
        #expect(running.map { $0["id"] as? Int } == [1, 2])
        let first = running[0]
        #expect(first["xqRunPid"] as? Int == 101 && first["xcode"] as? String == "Xcode 27.1 (Xcode-beta.app)")
        #expect(first["allSimulators"] as? Bool == true && first["runningSeconds"] as? Int == 120 && first["waitedSeconds"] as? Int == 80)
        #expect((first["usage"] as? [String: Double])?["gb"] == 4)
        #expect((first["notes"] as? [[String: String]])?.first?["kind"] == "simHeld")
        #expect(first["command"] as? String == "xcodebuild test" && first["take"] == nil)
        let held = running[1]
        #expect(held["take"] as? Bool == true && held["agentTake"] as? Bool == true && held["ownerPid"] as? Int == 300)
        #expect(held["inside"] as? [Int] == [310] && held["until"] != nil)

        let waiting = try #require(json["waiting"] as? [[String: Any]])
        #expect(waiting.count == 1 && waiting[0]["waiterPid"] as? Int == 400 && waiting[0]["position"] as? Int == 1)
        #expect(waiting[0]["until"] == nil && waiting[0]["inside"] == nil)

        let outside = try #require(json["outside"] as? [[String: Any]])
        #expect(outside.count == 1 && outside[0]["pid"] as? Int == 900 && outside[0]["seconds"] as? Int == 15)

        let sims = try #require(json["simulators"] as? [[String: Any]])
        #expect(sims.map { $0["udid"] as? String } == [lent.udid, used.udid, waited.udid])
        let lease = try #require(sims[0]["lease"] as? [String: Any])
        #expect(lease["job"] as? Int == 1 && lease["ownerPid"] as? Int == 50 && lease["id"] as? Int == 12 && lease["agent"] as? Bool == true)
        #expect(lease["until"] != nil && lease["label"] as? String == "MyApp test")
        #expect(sims[0]["status"] as? String == "booted, lent to #12 MyApp test (ends in 4 min)")
        #expect((sims[1]["usedOutsideXq"] as? [String: Any])?["pid"] as? Int == 900)
        #expect(sims[1]["lease"] == nil)
        #expect((sims[2]["waiting"] as? [[String: Any]])?.first?["id"] as? Int == 7)
        #expect(sims[2]["booted"] as? Bool == false && sims[2]["os"] as? String == "iOS 27.0")

        let recent = try #require(json["recent"] as? [[String: Any]])
        #expect(recent.map { $0["id"] as? Int } == [9, 0])
        #expect(recent[0]["seconds"] as? Int == 90 && recent[0]["exitStatus"] as? Int == 1 && recent[0]["result"] as? String == "failed (1)")
        #expect(recent[0]["xcode"] as? String == "Xcode 27.0" && recent[0]["avgCores"] as? Double == 1.5)
        #expect(recent[0]["peakGB"] as? Double == 2 && recent[0]["policy"] as? String == "agent (admitted)")
        #expect(recent[1]["exitStatus"] is NSNull && recent[1]["started"] == nil && recent[1]["result"] as? String == "cancelled")

        let value = try XQMCP.value(json)
        #expect(value.objectValue?["restartNeeded"] == true)

        // No simulators listed: no key
        let bare = await Snapshot.make(state: State(), config: c, procs: ProcTable([]), sims: [], resources: Self.roomy, evaluatePolicy: false)
        let plain = XQMCP.status(bare, history: 0)
        #expect(plain.json["simulators"] == nil && plain.json["restartNeeded"] as? Bool == false)
        #expect(plain.text.hasPrefix("xq \(XQVersion.current) (MCP server)\nMachine:"))
    }

    /// What explain and status say about a policy's answer
    @Test func policyAnswerTexts() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        var c = Config()
        let yes = Policy.Outcome.decided(.init(allow: true, reason: ""))
        let yesWhy = Policy.Outcome.decided(.init(allow: true, reason: "quiet"))
        let no = Policy.Outcome.decided(.init(allow: false, reason: "busy"))
        #expect(XQMCP.outcomeText(yes, config: c) == "one more fits")
        #expect(XQMCP.outcomeText(yesWhy, config: c) == "one more fits (quiet)")
        #expect(XQMCP.outcomeText(no, config: c) == "wait: busy")
        #expect(XQMCP.outcomeText(.failed("gate.js: boom"), config: c) == "failed: gate.js: boom (the built-in rule decides)")
        #expect(XQMCP.outcomeText(.builtin, config: c) == "built-in (see the built-in rule below)")
        c.policy = "agent"
        #expect(XQMCP.outcomeText(.builtin, config: c) == "an agent or a person admits each job, and each simulator to boot for a loan, beyond slots")
        c.agentTimeoutSeconds = 45
        #expect(XQMCP.outcomeText(.builtin, config: c)
            == "an agent or a person admits each job, and each simulator to boot for a loan, beyond slots (the built-in rule decides after 45 s)")
        try Data("function decide(ctx) {}".utf8).write(to: home.appendingPathComponent("policies/gate.js"))
        c.policy = "gate"
        Store.$home.withValue(home) {
            #expect(XQMCP.outcomeText(.builtin, config: c).hasPrefix("not asked (the job is admitted or held)"))
        }

        #expect(XQMCP.outcomeJSON(.builtin) as? [String: String] == ["kind": "builtin"])
        #expect(XQMCP.outcomeJSON(.failed("x"))["error"] as? String == "x")
        let decided = XQMCP.outcomeJSON(no)
        #expect(decided["kind"] as? String == "decided" && decided["allow"] as? Bool == false && decided["reason"] as? String == "busy")
    }

    /// explain asks a policy script about a job without a decision, and not about an admitted one
    @Test func explainWithAPolicyScript() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(#"function decide(ctx) { return {allow: false, reason: "only " + ctx.slots + " at once"} }"#.utf8)
            .write(to: home.appendingPathComponent("policies/gate.js"))
        var s = State()
        s.jobs = ["MyApp", "Widgets", "Sketchbook"].enumerated().map { i, p in
            Job(id: i + 1, label: p, cwd: "/w/\(p)", argv: ["xcodebuild", "build"], wrapperPid: Int32(100 + i), sims: [])
        }
        Scheduler.start(1, in: &s, sims: [])
        let procs = ProcTable(s.jobs.map { Proc(pid: $0.wrapperPid, ppid: 1, args: "xq run") })
        var c = Config()
        c.policy = "gate"
        c.jobCores = 1
        c.jobGB = 1
        c.rampSeconds = 0
        try await Store.$home.withValue(home) {
            let head = try await XQMCP.explain(job: nil, state: s, procs: procs, config: c, resources: Self.roomy)
            let policy = try #require(head.json["policy"] as? [String: Any])
            #expect(policy["kind"] as? String == "script" && (policy["script"] as? String)?.hasSuffix("policies/gate.js") == true)
            #expect((policy["answer"] as? [String: Any])?["reason"] as? String == "only 1 at once")
            #expect((head.json["blocker"] as? [String: Any])?["kind"] as? String == "policy")
            #expect(((head.json["blocker"] as? [String: Any])?["admitWouldHelp"]) as? Bool == true)
            #expect(head.text.contains("now: waits: only 1 at once") && head.text.contains("policy gate: wait: only 1 at once"),
                    "\(head.text)")

            // The third job: behind the second now, and stopped by the script at the head
            let third = try await XQMCP.explain(job: 3, state: s, procs: procs, config: c, resources: Self.roomy)
            #expect((third.json["atHead"] as? [String: Any])?["kind"] as? String == "policy")
            #expect(third.text.contains("at the head of the queue it would wait: only 1 at once"), "\(third.text)")

            // Admitted: the script is not asked, and the job may start
            var admitted = s
            admitted.decide(2, .init(kind: .admit, reason: "small", by: "MCP"))
            let a = try await XQMCP.explain(job: 2, state: admitted, procs: procs, config: c, resources: Self.roomy)
            #expect((a.json["policy"] as? [String: Any]).flatMap { $0["answer"] as? [String: Any] }?["kind"] as? String == "builtin")
            #expect(a.json["blocker"] is NSNull)
            #expect(a.text.contains("may start at its next check") && a.text.contains("admitted (MCP): small"), "\(a.text)")
            #expect(a.text.contains("policy gate: not asked (the job is admitted or held)"), "\(a.text)")
            _ = try XQMCP.value(a.json)

            await #expect(throws: (any Error).self) {
                try await XQMCP.explain(job: 42, state: s, procs: procs, config: c, resources: Self.roomy)
            }
        }
    }

    /// explain through the tool reads the scratch state; a missing job is an error
    @Test func explainTool() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { s in
                for (i, p) in ["MyApp", "Widgets"].enumerated() {
                    s.jobs.append(Job(id: i + 1, label: p, cwd: "/w/\(p)", argv: ["x"], wrapperPid: getpid(), sims: []))
                }
                s.nextId = 3
                Scheduler.start(1, in: &s, sims: [])
            }
            try Store.setConfigValue("maxSlots", 1)
            let r = await XQMCP.call("explain", ["job": 2])
            #expect(r.isError != true, "\(text(r))")
            #expect(text(r).hasPrefix("#2 Widgets (Widgets), place 1 of 1"), "\(text(r))")
            #expect(r.structuredContent?.objectValue?["blocker"]?.objectValue?["kind"] == "full")
            let head = await XQMCP.call("explain", nil)
            #expect(head.isError != true && text(head).hasPrefix("#2 Widgets"))
            let running = await XQMCP.call("explain", ["job": 1])
            #expect(running.isError == true && text(running) == "#1 MyApp is already running")
            let missing = await XQMCP.call("explain", ["job": 99])
            #expect(missing.isError == true && text(missing).contains("is not in the queue"), "\(text(missing))")
        }
    }

    /// Numbers, words and yes-or-no as agents send them
    @Test func readsArguments() throws {
        let a = XQMCP.Arguments([
            "n": .int(4), "whole": .double(3), "half": .double(2.5), "hash": .string(" #12 "), "word": .string("twelve"),
            "flag": .bool(true), "yes": .string("YES"), "no": .string("0"), "maybe": .string("maybe"),
            "blank": .string("  "), "name": .string("  MyApp \n"), "job": .null,
        ])
        #expect(a.int("n") == 4 && a.int("whole") == 3 && a.int("half") == nil && a.int("hash") == 12 && a.int("word") == nil)
        #expect(a.int("flag") == nil && a.int("missing") == nil)
        #expect(a.bool("flag") == true && a.bool("yes") == true && a.bool("no") == false && a.bool("maybe") == nil && a.bool("n") == nil)
        #expect(a.string("name") == "MyApp" && a.string("blank") == nil && a.string("n") == nil)
        #expect(try a.optionalJob() == nil, "null is no job")
        #expect(throws: (any Error).self) { try a.job() }
        #expect(try XQMCP.Arguments(["job": .string("#7")]).job() == 7)
        #expect(throws: (any Error).self) { try XQMCP.Arguments(["job": .string("seven")]).optionalJob() }
        #expect(XQMCP.Arguments(["b": .int(2), "a": .string("x")]).summary == "a: x, b: 2")
        #expect(XQMCP.Arguments([:]).summary == "")
    }

    /// Refusals that need no simulator: sim_give without a number or a simulator, take with no minutes, history
    /// with nothing in it
    @Test func refusalsWithoutSimulators() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            let give = await XQMCP.call("sim_give", [:])
            #expect(give.isError == true && text(give) == "give the job number sim_take returned, or the simulator")
            let none = await XQMCP.call("take", ["label": "MyApp in Xcode", "minutes": 0, "wait": 0])
            #expect(none.isError == true && text(none) == "minutes must be more than 0")
            #expect(Store.readState().jobs.isEmpty)
            let history = await XQMCP.call("history", ["count": 0])
            #expect(text(history) == "no history yet")
            #expect(history.structuredContent?.objectValue?["jobs"]?.arrayValue?.isEmpty == true)
            let policy = await XQMCP.call("policy_use", [:])
            #expect(policy.isError == true && text(policy).contains("give a policy name"))
            let config = await XQMCP.call("config_use", ["name": "  "])
            #expect(config.isError == true && text(config).contains("give a config name"))
        }
    }
}

/// `xq mcp` as a child process with fake simulators (XQ_FAKE_SIMULATORS), so that the tools that list, borrow and
/// boot simulators run without simctl
final class MCPSession {
    struct Reply {
        var isError: Bool
        var text: String
        var json: [String: Any]
    }

    struct NoAnswer: Error {}

    let process = Process()
    let input = Pipe.unshared()
    let output = Pipe.unshared()
    let lines = MCPStdioTests.Lines()
    private var nextId = 100

    var pid: Int32 { process.processIdentifier }

    init(_ cli: CLI, cwd: URL? = nil) async throws {
        guard let xq = MCPStdioTests.xq else { throw NoAnswer() }
        process.executableURL = URL(fileURLWithPath: xq)
        process.arguments = ["mcp"]
        process.environment = cli.environment([:])
        process.currentDirectoryURL = cwd ?? cli.home
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let lines = lines
        output.fileHandleForReading.readabilityHandler = { h in lines.append(h.availableData) }
        try process.run()
        try send(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                  "params": ["protocolVersion": "2025-06-18", "capabilities": [:] as [String: Any],
                             "clientInfo": ["name": "xq-tests", "version": "1"]]])
        _ = try await answer(1)
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    /// Sends a tool call without waiting for its answer; returns its id
    func start(_ name: String, _ arguments: [String: Any] = [:]) throws -> Int {
        nextId += 1
        try send(["jsonrpc": "2.0", "id": nextId, "method": "tools/call",
                  "params": ["name": name, "arguments": arguments] as [String: Any]])
        return nextId
    }

    func answer(_ id: Int, seconds: Double = 30) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            for line in lines.all {
                if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], o["id"] as? Int == id { return o }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NoAnswer()
    }

    func reply(_ id: Int) async throws -> Reply {
        let result = try await answer(id)["result"] as? [String: Any] ?? [:]
        let text = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        return Reply(isError: result["isError"] as? Bool == true, text: text, json: result["structuredContent"] as? [String: Any] ?? [:])
    }

    func call(_ name: String, _ arguments: [String: Any] = [:]) async throws -> Reply {
        try await reply(try start(name, arguments))
    }

    /// Closes its stdin, so that the server ends; it is stopped if it still runs 10 s later. It does not wait, so
    /// that defer can call it
    func close() {
        try? input.fileHandleForWriting.close()
        output.fileHandleForReading.readabilityHandler = nil
        let process = process
        Task {
            let deadline = Date().addingTimeInterval(10)
            while process.isRunning, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            if process.isRunning { process.terminate() }
        }
    }
}

/// take, give, sim_take, sim_give and sim_list through `xq mcp`, on fake simulators
@Suite struct MCPSimulatorToolTests {
    static let newPhone = "AAAA1111-0000-0000-0000-000000000001"
    static let oldPhone = "AAAA2222-0000-0000-0000-000000000002"
    static let pad = "BBBB1111-0000-0000-0000-000000000003"

    /// Writes the child's state from this process (the same files, under the same lock)
    func state(_ cli: CLI, _ body: (inout State) -> Void) throws {
        try Store.$home.withValue(cli.home) { try Store.update { s in body(&s) } }
    }

    func read(_ cli: CLI) -> State { Store.$home.withValue(cli.home) { Store.readState() } }

    func job(_ r: MCPSession.Reply) -> Int { (r.json["job"] as? [String: Any])?["id"] as? Int ?? 0 }

    /// Turns with simulators: unknown and never-lent ones are refused, as are ones this agent's process borrowed or
    /// waits for with sim_take; otherwise the turn holds them
    @Test func turnsWithSimulators() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "neverUse": ["\#(Self.oldPhone)"]}"#)
        defer { cli.remove() }
        let mcp = try await MCPSession(cli)
        defer { mcp.close() }

        let unknown = try await mcp.call("take", ["label": "A build", "simulators": ["Widgets phone"], "wait": 0])
        #expect(unknown.isError && unknown.text == "no such simulator: Widgets phone (see sim_list)", "\(unknown.text)")
        let never = try await mcp.call("take", ["label": "A build", "simulators": ["AAAA2222"], "wait": 0])
        #expect(never.isError && never.text.hasSuffix("is never lent (neverUse in the config)"), "\(never.text)")
        #expect(read(cli).jobs.isEmpty)

        // Borrowed with sim_take (it is free: lent and booted at once)
        #expect(!cli.booted(Self.newPhone))
        let shots = try await mcp.call("sim_take", ["simulator": "iPhone 17e", "label": "A shots", "wait": 0])
        let n = job(shots)
        #expect(!shots.isError && shots.text.hasPrefix("You have iPhone 17e (iOS 27.0): \(Self.newPhone)\n#\(n) A shots until "),
                "\(shots.text)")
        #expect(shots.json["taken"] as? Bool == true && shots.json["already"] as? Bool == false)
        #expect((shots.json["simulators"] as? [[String: Any]])?.first?["os"] as? String == "iOS 27.0")
        #expect(cli.booted(Self.newPhone))

        let lentToMe = try await mcp.call("take", ["label": "A build", "simulators": ["iPhone 17e"], "wait": 0])
        #expect(lentToMe.isError && lentToMe.text.contains("is lent to #\(n) A shots through this agent's process (sim_take)")
                && lentToMe.text.contains("sim_give job: \(n)"), "\(lentToMe.text)")
        #expect(try await mcp.call("sim_give", ["job": n]).text == "returned iPhone 17e (#\(n) A shots)")

        // Waited for with sim_take: someone else has it
        try state(cli) { s in
            s.leases = [Lease(udid: Self.newPhone, name: "iPhone 17e", label: "someone else", until: Date().addingTimeInterval(600))]
        }
        let wait = try await mcp.call("sim_take", ["simulator": "iPhone 17e", "label": "B rec", "wait": 0])
        let m = job(wait)
        #expect(!wait.isError && wait.text.hasPrefix("#\(m) B rec waits for iPhone 17e (place 1 of 1): lent to someone else"),
                "\(wait.text)")
        #expect(wait.json["taken"] as? Bool == false && wait.json["position"] as? Int == 1)
        #expect((wait.json["blocker"] as? [String: Any])?["kind"] as? String == "simulator")
        // The same label again: the same wait
        let same = try await mcp.call("sim_take", ["simulator": "iPhone 17e", "label": "B rec", "wait": 0])
        #expect(job(same) == m && read(cli).simWaits.count == 1)

        let behindMyWait = try await mcp.call("take", ["label": "B build", "simulators": "iPhone 17e", "wait": 0])
        #expect(behindMyWait.isError && behindMyWait.text.contains("is waited for by #\(m) B rec through this agent's process"),
                "\(behindMyWait.text)")
        #expect(try await mcp.call("sim_give", ["simulator": "iPhone 17e"]).text == "withdrew #\(m) B rec (waiting for iPhone 17e)")

        // Free again: the turn holds both simulators, which are booted
        try state(cli) { s in s.leases = [] }
        let turn = try await mcp.call("take", ["label": "C build", "simulators": ["iPhone 17e", "iPad Pro 11-inch (M5)"], "wait": 10])
        let k = job(turn)
        #expect(!turn.isError && turn.text.hasPrefix("You hold the turn: #\(k) C build until "), "\(turn.text)")
        #expect(turn.text.contains("Simulator iPhone 17e (iOS 27.0): \(Self.newPhone)"))
        #expect(turn.text.contains("Simulator iPad Pro 11-inch (M5) (iOS 27.0): \(Self.pad)"))
        #expect((turn.json["simulators"] as? [[String: Any]])?.count == 2 && turn.json["until"] != nil)
        #expect(read(cli).running.first?.sims == [Self.newPhone, Self.pad])

        // sim_take does not lend a simulator of that turn
        let ofTheTurn = try await mcp.call("sim_take", ["simulator": "BBBB", "label": "C shots", "wait": 0])
        #expect(ofTheTurn.isError && ofTheTurn.text.contains("belongs to the turn #\(k) C build"), "\(ofTheTurn.text)")

        let given = try await mcp.call("give", ["job": k])
        #expect(given.text == "gave back #\(k) C build and its simulators", "\(given.text)")
        #expect(read(cli).jobs.isEmpty && read(cli).leases.isEmpty)
    }

    /// A turn this server queued with a simulator keeps sim_take from lending it; a queued turn this server is not
    /// moving yet is picked up again; numbers of others are refused; sim_list and status show the simulators
    @Test func queuedTurnsAndOthersNumbers() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "maxSlots": 1}"#)
        defer { cli.remove() }
        // Something else holds the only slot
        try state(cli) { s in
            s.jobs = [Job(id: 1, label: "Widgets build", cwd: "/w/Widgets", argv: ["xcodebuild", "build"], wrapperPid: getpid(), sims: [])]
            s.nextId = 2
            Scheduler.start(1, in: &s, sims: [])
        }
        let mcp = try await MCPSession(cli)
        defer { mcp.close() }

        let queued = try await mcp.call("take", ["label": "D test", "simulators": ["iPad Pro 11-inch (M5)"], "wait": 0])
        #expect(!queued.isError && queued.text.hasPrefix("#2 D test waits (place 1 of 1): #1 Widgets build (Widgets) running"),
                "\(queued.text)")
        #expect((queued.json["blocker"] as? [String: Any])?["kind"] as? String == "full")
        let asked = try await mcp.call("sim_take", ["simulator": "iPad Pro 11-inch (M5)", "wait": 0])
        #expect(asked.isError && asked.text.contains("is asked for by the turn #2 D test, queued through this agent's process"),
                "\(asked.text)")

        // A turn queued for this server's process that it does not move yet (as after a restart)
        try state(cli) { s in
            var lost = Job(id: 5, label: "E later", cwd: "/w/MyApp", argv: [], wrapperPid: mcp.pid, sims: [Self.pad])
            lost.agentTake = true
            s.jobs.append(lost)
            s.nextId = 50
        }
        let picked = try await mcp.call("take", ["job": 5, "wait": 0])
        #expect(!picked.isError && picked.text.hasPrefix("#5 E later waits (place 2 of 2): #2 D test"), "\(picked.text)")
        #expect(picked.json["position"] as? Int == 2)

        // Numbers that are not this agent's
        try state(cli) { s in
            s.simWaits = [SimWait(id: 40, udid: Self.oldPhone, name: "iPhone 17e", label: "Sketchbook rec", waiter: getpid(), owner: nil,
                                  minutes: 5)]
            s.leases = [Lease(udid: Self.oldPhone, name: "iPhone 17e", label: "someone else", until: Date().addingTimeInterval(600))]
        }
        let others = try await mcp.call("sim_take", ["job": 40, "wait": 0])
        #expect(others.isError && others.text == "#40 is not a simulator borrowed through this agent's process (see sim_list)")
        let gone = try await mcp.call("sim_take", ["job": 41, "wait": 0])
        #expect(gone.isError && gone.text.hasPrefix("#41 is neither waiting nor lent any more"))

        let list = try await mcp.call("sim_list")
        #expect(!list.isError)
        let sims = try #require(list.json["simulators"] as? [[String: Any]])
        #expect(sims.count == 3)
        #expect(list.text.contains("iPhone 17e (iOS 26.2) AAAA2222  shut down, lent to someone else (ends in 9 min), waiting: #40 Sketchbook rec"),
                "\(list.text)")
        let status = try await mcp.call("status", ["simulators": true, "history": 0])
        let notable = try #require(status.json["simulators"] as? [[String: Any]])
        #expect(Set(notable.compactMap { $0["udid"] as? String }) == [Self.oldPhone, Self.pad], "booted, lent or waited for")

        let explain = try await mcp.call("explain", ["job": 5])
        #expect(!explain.isError && explain.text.hasPrefix("#5 E later (MyApp), place 2 of 2"), "\(explain.text)")

        #expect(try await mcp.call("give", ["job": 5]).text == "gave back #5 E later and its simulators")
        #expect(try await mcp.call("give", ["job": 2]).text == "gave back #2 D test and its simulators")
    }

    /// Between calls, the server lends a waiting agent its simulator and boots it; a wait given up while sim_take
    /// waits ends that call
    @Test func lendingBetweenCallsAndAWaitGivenUp() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        try state(cli) { s in
            s.leases = [Lease(udid: Self.oldPhone, name: "iPhone 17e", label: "someone else", until: Date().addingTimeInterval(600))]
        }
        let mcp = try await MCPSession(cli)
        defer { mcp.close() }

        let wait = try await mcp.call("sim_take", ["simulator": "AAAA2222", "label": "F rec", "wait": 0])
        let n = job(wait)
        #expect(!wait.isError && wait.text.hasPrefix("#\(n) F rec waits for iPhone 17e"), "\(wait.text)")
        try state(cli) { s in s.leases = [] }
        try await cli.eventually("the server lends and boots the simulator", seconds: 15) { cli.booted(Self.oldPhone) }
        #expect(read(cli).leases.map(\.id) == [n] && read(cli).simWaits.isEmpty)
        let got = try await mcp.call("sim_take", ["job": n, "wait": 0])
        #expect(got.text.hasPrefix("You already have iPhone 17e (iOS 26.2): \(Self.oldPhone)"), "\(got.text)")
        #expect(got.json["already"] as? Bool == true)

        // Someone gives up the wait while sim_take waits for it
        try state(cli) { s in
            s.leases.append(Lease(udid: Self.pad, name: "iPad Pro 11-inch (M5)", label: "someone else", until: Date().addingTimeInterval(600)))
        }
        let id = try mcp.start("sim_take", ["simulator": "iPad Pro 11-inch (M5)", "label": "G rec", "wait": 8])
        try await cli.eventually("the wait is in line") { read(cli).simWaits.contains { $0.label == "G rec" } }
        try await Task.sleep(for: .milliseconds(500))
        try state(cli) { s in s.simWaits.removeAll { $0.label == "G rec" } }
        let ended = try await mcp.reply(id)
        #expect(ended.isError && ended.text.hasPrefix("#") && ended.text.contains("is neither waiting nor lent any more"), "\(ended.text)")

        #expect(try await mcp.call("sim_give", ["job": n]).text == "returned iPhone 17e (#\(n) F rec)")
        // Given back again: not an error, it says when and how it ended
        let again = try await mcp.call("sim_give", ["job": n])
        #expect(!again.isError && again.text.hasPrefix("#\(n) F rec (iPhone 17e) was already returned at "), "\(again.text)")
        #expect(again.text.hasSuffix(": given back (MCP); nothing to give back"), "\(again.text)")
        let already = try #require(again.json["already"] as? [String: Any])
        #expect(already["id"] as? Int == n && already["how"] as? String == "given" && already["lent"] as? Bool == true)
        #expect(already["reason"] as? String == "given back (MCP)" && already["at"] is String)
        let retake = try await mcp.call("sim_take", ["job": n, "wait": 0])
        #expect(retake.isError && retake.text.contains("was already returned") && retake.text.hasSuffix("call sim_take without job to borrow it again"), "\(retake.text)")
    }

    /// A turn that leaves the queue while take waits for it (someone cancelled it) ends the wait with an error. In a
    /// child process: the turns a server moves along are kept per process
    @Test func aTurnThatLeavesTheQueueWhileWaiting() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "maxSlots": 1}"#)
        defer { cli.remove() }
        try state(cli) { s in
            s.jobs = [Job(id: 1, label: "Widgets build", cwd: "/w/Widgets", argv: ["xcodebuild"], wrapperPid: getpid(), sims: [])]
            s.nextId = 2
            Scheduler.start(1, in: &s, sims: [])
        }
        let mcp = try await MCPSession(cli)
        defer { mcp.close() }
        let id = try mcp.start("take", ["label": "MyApp in Xcode", "wait": 8])
        try await cli.eventually("the turn is queued") { read(cli).waiting.contains { $0.id == 2 } }
        // Taken out while take sleeps between its looks at the queue (every 2 s)
        try await Task.sleep(for: .milliseconds(1_000))
        try state(cli) { s in s.jobs.removeAll { $0.id == 2 } }
        let r = try await mcp.reply(id)
        #expect(r.isError && r.text == "#2 left the queue while waiting (someone cancelled it?)", "\(r.text)")
        #expect(read(cli).jobs.map(\.id) == [1])
    }

    /// policy_use says when the project the server runs in sets its own policy
    @Test func policyUseInAProjectWithItsOwnPolicy() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let project = cli.home.appendingPathComponent("MyApp")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".xq"), withIntermediateDirectories: true)
        try Data(#"{"policy": "sims"}"#.utf8).write(to: project.appendingPathComponent(".xq/config.json"))
        let mcp = try await MCPSession(cli, cwd: project)
        defer { mcp.close() }

        let use = try await mcp.call("policy_use", ["name": "agent"])
        #expect(!use.isError && use.text.hasPrefix("using the policy agent (config default). Note: the project at "), "\(use.text)")
        #expect(use.text.contains("sets its own policy, which wins there"))
        #expect((use.json["notes"] as? [String])?.count == 1)
        let list = try await mcp.call("policy_list")
        #expect(list.json["inUse"] as? String == "sims", "the project's policy wins in the project")
        #expect(list.text.contains("* sims"))
    }
}
