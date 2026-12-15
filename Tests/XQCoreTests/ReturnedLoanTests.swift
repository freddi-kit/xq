import Foundation
import Testing
@testable import XQCore

/// Loans and waits that have ended are remembered with when and how (State.returnedLoans), so that giving one back
/// again says what became of it instead of failing; and the shell above xq sim take is told apart: a script file or not
@Suite(.serialized) struct ReturnedLoanTests {
    let sim = Sim(udid: "S1-UDID", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: true)
    var procs: ProcTable { ProcTable([Proc(pid: 500, ppid: 1, args: "xq sim take"), Proc(pid: 600, ppid: 1, args: "xq sim take")]) }
    var config: Config { var c = Config(); c.watch = ["no-such-process"]; return c }

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-returned-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(#"{"watch": ["no-such-process"], "rampSeconds": 0}"#.utf8).write(to: url.appendingPathComponent("config.json"))
        return url
    }

    /// Given back once: giving it back again (by #number or by bare number) says when and how, without an error.
    /// A number xq never lent is still refused
    @Test func givingBackTwiceSaysHowItEnded() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let w = try Lending.enqueue(sim, label: "shots", minutes: 10, owner: nil, waiter: 500)
            _ = try Lending.step(w.id, procs: procs, config: config, sims: [sim])
            guard case .returned = try Control.giveSim("#\(w.id)", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "xq sim give") else {
                Issue.record("not returned")
                return
            }
            let r = try #require(Store.readState().returned(w.id))
            #expect(r.kind == .given && r.by == "xq sim give" && r.wasLent && r.name == "iPhone 17e" && r.label == "shots")
            for key in ["#\(w.id)", "\(w.id)"] {
                let again = try Control.giveSim(key, force: false, mine: { _ in false }, mineWait: { _ in false }, by: "test")
                guard case .already(let a) = again else {
                    Issue.record("\(key): not told how it ended")
                    return
                }
                #expect(a == r)
                #expect(again.text.hasPrefix("#\(w.id) shots (iPhone 17e) was already returned at "), "\(again.text)")
                #expect(again.text.hasSuffix(": given back (xq sim give); nothing to give back"), "\(again.text)")
            }
            #expect(throws: Control.GiveRefusal.notBorrowed("#99")) {
                try Control.giveSim("#99", force: false, mine: { _ in true }, mineWait: { _ in true }, by: "test")
            }
            // A command that needs a job says what the number was
            #expect(Control.missing(w.id, in: Store.readState()).contains("was already returned"))
            #expect(Control.missing(w.id, in: Store.readState()).hasSuffix("(it was a loan of a simulator, not a job)"))
        }
    }

    /// A wait given up before it was lent, and one given up just after: each says so
    @Test func givingUpAWaitOrALoan() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let w = try Lending.enqueue(sim, label: "first", minutes: 10, owner: nil, waiter: 500)
            #expect(try Lending.cancel(w.id, by: "Ctrl-C")?.id == w.id)
            let r = try #require(Store.readState().returned(w.id))
            #expect(r.kind == .withdrawn && !r.wasLent && r.by == "Ctrl-C")
            #expect(r.text().contains("was already withdrawn at ") && r.text().hasSuffix(", before it was lent: given up (Ctrl-C)"), "\(r.text())")
            #expect(Control.missing(w.id, in: Store.readState()).hasSuffix("(it was a wait for a simulator, not a job)"))

            let x = try Lending.enqueue(sim, label: "second", minutes: 10, owner: nil, waiter: 500)
            _ = try Lending.step(x.id, procs: procs, config: config, sims: [sim])
            _ = try Lending.cancel(x.id, by: "menu")
            #expect(Store.readState().returned(x.id)?.kind == .given)
            #expect(Store.readState().returned(x.id)?.reason == "given back (menu)")
        }
    }

    /// Cleaning up records why: the owner exited, the minutes ran out (at the time they did), the job ended, or the
    /// waiter exited. Loans without a number are not recorded (nobody gives them back by number)
    @Test func tidyRecordsHowLoansEnded() {
        let now = Date()
        let since = now.addingTimeInterval(-3_600)
        var s = State()
        s.leases = [
            Lease(udid: "A", name: "iPhone 17e", label: "script", until: now.addingTimeInterval(600), since: since, ownerPid: 700, id: 1),
            Lease(udid: "B", name: "iPad Air", label: "shots", until: now.addingTimeInterval(-60), since: since.addingTimeInterval(-60), id: 2),
            Lease(udid: "C", name: "iPad mini", label: "#9 MyApp tests", jobId: 9, since: since, id: 3),
            Lease(udid: "D", name: "iPhone Air", label: "agent", until: now.addingTimeInterval(600), since: since, ownerPid: 701, id: 4, agent: true),
            Lease(udid: "E", name: "iPhone 17", label: "no number", until: now.addingTimeInterval(-1), since: since),
        ]
        s.simWaits = [SimWait(id: 5, udid: "A", name: "iPhone 17e", label: "waiter", waiter: 702, owner: nil, minutes: 5, since: since),
                      SimWait(id: 6, udid: "A", name: "iPhone 17e", label: "agent wait", waiter: 703, owner: nil, minutes: 5, since: since, agent: true)]
        Scheduler.tidy(&s, procs: ProcTable([Proc(pid: 500, ppid: 1, args: "xq")], taken: now), now: now)
        #expect(s.leases.isEmpty && s.simWaits.isEmpty)
        let reasons = s.returnedLoans.sorted { $0.id < $1.id }.map { "#\($0.id) " + ($0.reason ?? "?") }
        #expect(reasons == ["#1 its owner (pid 700) exited", "#2 ran out after 60 min", "#3 its job #9 ended",
                            "#4 the agent that borrowed it exited", "#5 its xq sim take (pid 702) exited",
                            "#6 the agent that waited for it exited"])
        #expect(s.returned(2)?.at == now.addingTimeInterval(-60), "ran out when its minutes ended")
    }

    /// The words, the time, and a kind that a newer xq may write
    @Test func textAndTime() {
        let now = Date()
        let r = ReturnedLoan(.ownerExited, id: 13, name: "iPhone 17e", label: "shots", pid: 4242, at: now)
        #expect(r.text(now: now) == "#13 shots (iPhone 17e) was already returned \(Format.clock(now, now: now)): its owner (pid 4242) exited")
        #expect(Format.clock(now, now: now).hasPrefix("at "))
        let earlier = now.addingTimeInterval(-3 * 86_400)
        #expect(Format.clock(earlier, now: now).hasPrefix("on ") && Format.clock(earlier, now: now).contains(" at "))
        var unknown = r
        unknown.how = "somethingNew"
        #expect(unknown.kind == nil && unknown.reason == nil && unknown.wasLent)
        #expect(unknown.text(now: now).hasSuffix("was already returned \(Format.clock(now, now: now))"))
        #expect(ReturnedLoan(.ranOut, id: 1, name: "n", label: "l", at: now).reason == "ran out")
        #expect(ReturnedLoan(.given, id: 1, name: "n", label: "l", at: now).reason == "given back")
        #expect(ReturnedLoan(.ownerExited, id: 1, name: "n", label: "l", at: now).reason == "its owner exited")
        #expect(ReturnedLoan(.jobEnded, id: 1, name: "n", label: "l", at: now).reason == "its job ended")
    }

    /// Kept to the last 100, one per number; one without a number is not kept
    @Test func keepsTheLastOnes() {
        var s = State()
        for i in 1...(State.returnedLimit + 5) { s.noteReturned(ReturnedLoan(.given, id: i, name: "n", label: "l", at: Date())) }
        #expect(s.returnedLoans.count == State.returnedLimit && s.returnedLoans.first?.id == 6)
        s.noteReturned(ReturnedLoan(.ranOut, id: 50, name: "n", label: "l", at: Date()))
        #expect(s.returnedLoans.filter { $0.id == 50 }.count == 1 && s.returned(50)?.kind == .ranOut)
        s.noteReturned(ReturnedLoan(.given, id: 0, name: "n", label: "l", at: Date()))
        #expect(s.returned(0) == nil)
    }

    /// An older state file (no returnedLoans) reads as before; a list that cannot be read is dropped, not the state;
    /// the list is written and read back
    @Test func stateFilesOldAndNew() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let old = try decoder.decode(State.self, from: Data(#"{"nextId": 7, "leases": [], "history": []}"#.utf8))
        #expect(old.nextId == 7 && old.returnedLoans.isEmpty)
        let bad = try decoder.decode(State.self, from: Data(#"{"nextId": 8, "returnedLoans": "not a list"}"#.utf8))
        #expect(bad.nextId == 8 && bad.returnedLoans.isEmpty)
        let partial = try decoder.decode(State.self, from: Data(#"{"returnedLoans": [{"id": 3, "how": "teleported", "at": "2026-12-16T03:04:05Z"}]}"#.utf8))
        #expect(partial.returnedLoans.first?.label == "?" && partial.returnedLoans.first?.kind == nil)

        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let at = Date(timeIntervalSince1970: 1_800_000_000)
            try Store.update { s in s.noteReturned(ReturnedLoan(.ranOut, id: 4, name: "iPhone 17e", label: "shots", minutes: 60, at: at)) }
            #expect(Store.readState().returned(4) == ReturnedLoan(.ranOut, id: 4, name: "iPhone 17e", label: "shots", minutes: 60, at: at))
        }
    }

    /// The script a shell runs, from its exact arguments; nothing for a terminal or for commands given with -c or -s
    @Test func shellScripts() {
        #expect(Proc.shellScript(["/bin/bash", "Tools/shots.sh"]) == "Tools/shots.sh")
        #expect(Proc.shellScript(["/bin/zsh", "-e", "./shots.zsh", "arg"]) == "./shots.zsh")
        #expect(Proc.shellScript(["sh", "-o", "errexit", "run.sh"]) == "run.sh")
        #expect(Proc.shellScript(["bash", "-eo", "pipefail", "run.sh"]) == "run.sh")
        #expect(Proc.shellScript(["bash", "--norc", "--", "run.sh"]) == "run.sh")
        #expect(Proc.shellScript(["bash", "--rcfile", "x", "run.sh"]) == "run.sh")
        #expect(Proc.shellScript(["/bin/zsh", "-c", "-l", "xq sim take x"]) == nil)
        #expect(Proc.shellScript(["/bin/zsh", "-lc", "xq sim take x"]) == nil)
        #expect(Proc.shellScript(["bash", "-s", "arg"]) == nil)
        #expect(Proc.shellScript(["-zsh"]) == nil)
        #expect(Proc.shellScript(["/bin/zsh", "-il"]) == nil)
        #expect(Proc.shellScript(["bash", "--"]) == nil)
        #expect(Proc.shellScript(["python3", "run.py"]) == nil)
        #expect(Proc.shellScript([]) == nil)
    }
}
