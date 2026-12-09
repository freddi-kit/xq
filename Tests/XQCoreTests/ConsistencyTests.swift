import Foundation
import MCP
import Testing
@testable import XQCore

/// The same thing is named, found and told the same way everywhere (CLI, MCP, status)
@Suite(.serialized) struct ConsistencyTests {
    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-same-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"], "rampSeconds": 0}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// A simulator by name, UDID, or the first characters xq status shows (only when they name one)
    @Test func simulatorsResolveTheSameWayEverywhere() {
        let sims = [Sim(udid: "2683EE69-8CCD-4A4F-9B9E-000000000001", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-0", booted: false),
                    Sim(udid: "2683EE70-0000-4A4F-9B9E-000000000002", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false),
                    Sim(udid: "ABCD1234-0000-4A4F-9B9E-000000000003", name: "iPad Air", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false)]
        #expect(Sims.resolve("iPhone 17e", in: sims)?.udid.hasPrefix("2683EE70") == true, "the newest OS")
        #expect(Sims.resolve("abcd1234", in: sims)?.name == "iPad Air")
        #expect(Sims.resolve("2683EE69", in: sims)?.runtime.hasSuffix("26-0") == true)
        #expect(Sims.resolve("2683EE", in: sims) == nil, "names two")
        #expect(Sims.resolve("ab", in: sims) == nil, "too short to be meant as a UDID")
    }

    /// A number that is not a job says what it is
    @Test func numbersThatAreNotJobsSayWhatTheyAre() {
        var s = State()
        s.simWaits = [SimWait(id: 3, udid: "U", name: "iPhone 17e", label: "shots", waiter: 5, owner: nil, minutes: 5)]
        s.leases = [Lease(udid: "V", name: "iPad Air", label: "recording", id: 4)]
        s.history = [Done(id: 2, label: "MyApp tests", project: "MyApp", status: 0, started: Date(), ended: Date())]
        #expect(Control.missing(3, in: s).contains("waiting for the simulator iPhone 17e") && Control.missing(3, in: s).contains("xq sim give 3"))
        #expect(Control.missing(4, in: s).contains("loan of the simulator iPad Air"))
        #expect(Control.missing(2, in: s) == "#2 MyApp tests has already ended: succeeded (see xq history)")
        #expect(Control.missing(9, in: s) == "#9 is not in the queue (see xq status)")
    }

    /// MCP cancel on a turn: taken back, and no signal is claimed. The turn's pid is shown as its owner's
    @Test func cancellingATurnSignalsNothing() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { s in
                s.jobs = [Job(id: 1, label: "MyApp in Xcode", cwd: "/w/MyApp", argv: [], wrapperPid: getpid(), sims: [])]
                s.nextId = 2
                Scheduler.start(1, in: &s, sims: [])
            }
            let json = XQMCP.jobJSON(Store.readState().jobs[0])
            #expect(json["ownerPid"] as? Int == Int(getpid()) && json["xqRunPid"] == nil)
            let r = await XQMCP.call("cancel", ["job": 1])
            #expect(text(r) == "took back #1 MyApp in Xcode (a turn: nothing was signalled).", "\(text(r))")
            #expect(Store.readState().jobs.isEmpty)
        }
    }

    /// sim_take on a simulator in this agent's own turn answers at once instead of waiting for that turn
    @Test func simTakeInsideTheAgentsOwnTurn() async throws {
        guard let real = await Sims.list().first else { return }
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { s in
                var t = Job(id: 1, label: "A in Xcode", cwd: "/w/MyApp", argv: [], wrapperPid: Turn.agentOwner, sims: [real.udid])
                t.agentTake = true
                s.jobs = [t]
                s.nextId = 2
                Scheduler.start(1, in: &s, sims: [real])
            }
            let r = await XQMCP.call("sim_take", ["simulator": .string(real.udid), "wait": 0])
            #expect(r.isError == true && text(r).contains("belongs to the turn #1 A in Xcode"), "\(text(r))")
            #expect(Store.readState().simWaits.isEmpty)
        }
    }
}
