import Foundation
import MCP
import Testing
@testable import XQCore

/// Jobs, turns and simulator waits and loans share one counter of numbers, but each kind is given back or stopped
/// with its own command. Where a number is first shown, xq says which command takes it; a command given a number of
/// the other kind says what that number is and which command to use, and does nothing to it
@Suite struct NumberHintsTests {
    static let ios27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
    let phone = Sim(udid: "FFFF0001-XQ", name: "iPhone 17e", runtime: ios27, booted: true)
    let pad = Sim(udid: "FFFF0002-XQ", name: "iPad mini", runtime: ios27, booted: true)

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-number-hints-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("policies"), withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"]}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    func text(_ r: CallTool.Result) -> String {
        r.content.compactMap { if case .text(let t, _, _) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    /// A job (#5, with a simulator it borrowed), a turn (#6), a loan (#7), a wait (#8), and an ended job (#4)
    func mixed() -> State {
        var s = State()
        var turn = Job(id: 6, label: "Widgets in Xcode", cwd: "/w/Widgets", argv: [], wrapperPid: 300, sims: [])
        turn.agentTake = true
        s.jobs = [Job(id: 5, label: "MyApp tests", cwd: "/w/MyApp", argv: ["xcodebuild", "test"], wrapperPid: 200, sims: [phone.udid]),
                  turn]
        s.leases = [Lease(udid: phone.udid, name: phone.name, label: "#5 MyApp tests", jobId: 5),
                    Lease(udid: pad.udid, name: pad.name, label: "shots", ownerPid: 400, id: 7)]
        s.simWaits = [SimWait(id: 8, udid: phone.udid, name: phone.name, label: "recording", waiter: 500, owner: nil, minutes: 5,
                              since: Date())]
        s.history = [Done(id: 4, label: "Sketchbook build", project: "Sketchbook", status: 1, started: Date(), ended: Date())]
        s.nextId = 9
        return s
    }

    @Test func whatANumberIsForTheCommandsOfLoans() {
        let s = mixed()
        #expect(Control.notALoan(5, in: s) == "#5 MyApp tests is a job, not a simulator loan: its simulators are returned when "
                + "it ends (to stop it: xq cancel 5, or the MCP tool cancel)")
        #expect(Control.notALoan(6, in: s) == "#6 Widgets in Xcode is a turn, not a simulator loan: give it back with xq give 6 "
                + "(or the MCP tool give)")
        #expect(Control.notALoan(4, in: s) == "#4 Sketchbook build was a job, not a simulator loan, and has already ended: "
                + "\(Format.status(1)) (see xq history)")
        // Loans, waits and unknown numbers are not jobs
        #expect(Control.notALoan(7, in: s) == nil && Control.notALoan(8, in: s) == nil && Control.notALoan(99, in: s) == nil)
    }

    /// xq sim give (and sim_give) with the number of a job or a turn: refused with what it is, nothing changes
    @Test func givingBackAJobNumberSaysWhatItIs() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            try Store.update { $0 = mixed() }
            let s = Store.readState()
            for key in ["#5", "5"] {
                #expect(throws: Control.GiveRefusal.notALoan(Control.notALoan(5, in: s)!)) {
                    try Control.giveSim(key, force: true, mine: { _ in true }, mineWait: { _ in true }, by: "test")
                }
            }
            #expect(throws: Control.GiveRefusal.notALoan(Control.notALoan(6, in: s)!)) {
                try Control.giveSim("#6", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test")
            }
            #expect(throws: Control.GiveRefusal.notALoan(Control.notALoan(4, in: s)!)) {
                try Control.giveSim("4", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test")
            }
            // Nothing was returned or withdrawn, and an unknown number is still "not borrowed"
            let after = Store.readState()
            #expect(after.leases.count == 2 && after.simWaits.count == 1 && after.jobs.count == 2)
            #expect(throws: Control.GiveRefusal.notBorrowed("#99")) {
                try Control.giveSim("#99", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test")
            }
            #expect(Control.GiveRefusal.notALoan("x").description == "x")
        }
    }

    /// The MCP tools answer a number of the other kind with what it is and which tool takes it
    @Test func mcpToolsSayWhatANumberIs() async throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try await Store.$home.withValue(home) {
            try Store.update { $0 = mixed() }
            let s = Store.readState()

            let simGive = await XQMCP.call("sim_give", ["job": 5])
            #expect(simGive.isError == true && text(simGive) == Control.notALoan(5, in: s), "\(text(simGive))")
            let simTake = await XQMCP.call("sim_take", ["job": 6])
            #expect(simTake.isError == true && text(simTake) == Control.notALoan(6, in: s), "\(text(simTake))")

            // give and take with a loan's or a wait's number
            let give = await XQMCP.call("give", ["job": 7])
            #expect(give.isError == true && text(give) == Control.missing(7, in: s), "\(text(give))")
            #expect(text(give).contains("not a job") && text(give).contains("sim_give"))
            let take = await XQMCP.call("take", ["job": 8])
            #expect(take.isError == true && text(take) == Control.missing(8, in: s), "\(text(take))")
            // give with a job that runs a command, an ended job, and another agent's turn
            let job = await XQMCP.call("give", ["job": 5])
            #expect(job.isError == true && text(job) == "#5 MyApp tests is a job that runs a command, not a turn: it ends "
                    + "with its command (to stop it: cancel with job: 5)", "\(text(job))")
            let ended = await XQMCP.call("give", ["job": 4])
            #expect(ended.isError == true && text(ended).contains("has already ended"), "\(text(ended))")
            let other = await XQMCP.call("give", ["job": 6])
            #expect(other.isError == true && text(other) == "#6 is not a turn taken through this agent's process (see status)")
            // cancel with a loan's number
            let cancel = await XQMCP.call("cancel", ["job": 7])
            #expect(cancel.isError == true && text(cancel) == Control.missing(7, in: s), "\(text(cancel))")

            // Nothing changed
            let after = Store.readState()
            #expect(after.jobs.map(\.id) == [5, 6] && after.leases.count == 2 && after.simWaits.map(\.id) == [8])
        }
    }

    /// xq status says how to give back a loan that has a number, but not a job's loan (returned when the job ends)
    @Test func statusSaysHowToGiveBackALoan() async {
        let s = mixed()
        let snap = await Snapshot.make(state: s, config: Config(), procs: ProcTable([]), sims: [phone, pad],
                                       resources: Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0),
                                       evaluatePolicy: false)
        let lines = Format.report(snap).components(separatedBy: "\n")
        #expect(lines.contains("  iPad mini (iOS 27.0) FFFF0002  booted, lent to #7 shots, give back with xq sim give 7"),
                "\(lines)")
        let job = lines.first { $0.hasPrefix("  iPhone 17e") } ?? ""
        #expect(job.contains("lent to #5 MyApp tests") && !job.contains("give back"), "\(job)")
        // The same words in xq sim list, sim_list and the JSON; the menu has a button instead
        #expect(Format.simLine(pad, in: snap).hasSuffix("lent to #7 shots, give back with xq sim give 7"))
        #expect(StatusReport.SimInfo(pad, in: snap).status == "booted, lent to #7 shots, give back with xq sim give 7")
        #expect(Format.simLine(pad, in: snap, giveHint: false).hasSuffix("booted, lent to #7 shots"))
    }
}

/// Where xq first shows a number, it says which command takes it
@Suite(.serialized) struct CLINumberHintsTests {
    @Test func runSaysHowToStopItAndSimGiveRefusesAJob() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let ok = try await cli.run(["run", "--no-auto-sim", "--", "/usr/bin/true"])
        #expect(ok.status == 0, "\(ok.err)")
        #expect(ok.err.contains("#1 true: starting") && ok.err.contains("(stop with: xq cancel 1)\n"), "\(ok.err)")

        // A job waits behind a held one: its first waiting line says how to stop it, the next ones do not
        try cli.edit { s in
            s.jobs = [Job(id: 2, label: "MyApp", cwd: "/w/MyApp", argv: ["x"], wrapperPid: getpid(), sims: [])]
            s.nextId = 3
            _ = s.decide(2, Job.Decision(kind: .hold, reason: "later", by: "test"))
        }
        let waiter = try await cli.background(["run", "-l", "Widgets", "--no-auto-sim", "--", "/usr/bin/true"])
        defer { waiter.stop() }
        try await cli.eventually("it waits") { waiter.err.contains("#3 Widgets: waiting") }
        #expect(waiter.err.contains("(stop with: xq cancel 3)"), "\(waiter.err)")

        // xq sim give with the number of a job: what it is, and which command takes it; nothing is cancelled
        let give = try await cli.run(["sim", "give", "3"])
        #expect(give.status == 1)
        #expect(give.err.contains("#3 Widgets is a job, not a simulator loan: its simulators are returned when it ends "
                                  + "(to stop it: xq cancel 3, or the MCP tool cancel)"), "\(give.err)")
        #expect(cli.state().jobs.map(\.id) == [2, 3])
        // The other way round: xq cancel and xq give with a loan's number
        let n = try await cli.lendElsewhere("iPhone 17e", label: "shots")
        let cancel = try await cli.run(["cancel", "\(n)"])
        #expect(cancel.status != 0 && cancel.err.contains("#\(n) is the loan of the simulator iPhone 17e to shots, not a job"),
                "\(cancel.err)")
        let giveTurn = try await cli.run(["give", "\(n)"])
        #expect(giveTurn.status != 0 && giveTurn.err.contains("not a job (return it with xq sim give \(n)"), "\(giveTurn.err)")
        #expect(cli.state().leases.map(\.id) == [n])
    }

    @Test func simTakeSaysHowToWithdrawItsWait() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let n = try await cli.lendElsewhere("AAAA1111", label: "MyApp")
        let waiter = try await cli.background(["sim", "take", "AAAA1111", "-l", "Widgets", "--no-boot"])
        defer { waiter.stop() }
        let w = n + 1
        try await cli.eventually("it waits") { waiter.err.contains("#\(w) Widgets: waiting for iPhone 17e") }
        #expect(waiter.err.contains("(withdraw with: xq sim give \(w))"), "\(waiter.err)")
        // The status names the command that gives the loan back
        let status = try await cli.run(["status"])
        #expect(status.out.contains("lent to #\(n) MyApp (ends in ") && status.out.contains("give back with xq sim give \(n)"),
                "\(status.out)")
    }
}
