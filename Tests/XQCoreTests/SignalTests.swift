import Foundation
import Testing
@testable import XQCore

/// A job ended by a signal: stopped from outside (stopped (SIGTERM)), or crashed (failed (SIGSEGV)), not failed (143)
@Suite struct SignalTests {
    static let then = Date(timeIntervalSince1970: 1_765_520_000)

    static func done(_ id: Int, _ status: Int32?, signal: Int32? = nil) -> Done {
        Done(id: id, label: "Widgets tests", project: "Widgets", status: status, signal: signal,
             started: then.addingTimeInterval(-90), ended: then)
    }

    @Test func outcomes() {
        // The signal reported for the command
        #expect(Format.status(143, signal: SIGTERM) == "stopped (SIGTERM)")
        #expect(Format.status(130, signal: SIGINT) == "stopped (SIGINT)")
        #expect(Format.status(137, signal: SIGKILL) == "stopped (SIGKILL)")
        #expect(Format.status(141, signal: SIGPIPE) == "stopped (SIGPIPE)")
        #expect(Format.status(139, signal: SIGSEGV) == "failed (SIGSEGV)")
        #expect(Format.status(134, signal: SIGABRT) == "failed (SIGABRT)")
        // A shell's 128 + N, for the signals sent to stop a program
        #expect(Format.status(143) == "stopped (SIGTERM)")
        #expect(Format.status(129) == "stopped (SIGHUP)")
        #expect(Format.status(130) == "stopped (SIGINT)")
        #expect(Format.status(131) == "stopped (SIGQUIT)")
        #expect(Format.status(137) == "stopped (SIGKILL)")
        // Other statuses stay exit codes: a crash under a shell stays a failure, and so does anything else
        #expect(Format.status(139) == "failed (139)")
        #expect(Format.status(141) == "failed (141)")
        #expect(Format.status(128) == "failed (128)")
        #expect(Format.status(1) == "failed (1)")
        #expect(Format.status(65) == "failed (65)")
        #expect(Format.status(270) == "failed (270)")
        // The rest as before
        #expect(Format.status(nil) == "cancelled")
        #expect(Format.status(0) == "succeeded")
        #expect(Format.status(-1) == "xq run died")
        #expect(Format.status(Format.timeRanOut) == "ran out of time")
        // A number that is not a signal
        #expect(Format.status(128 + 40, signal: 40) == "failed (168)")
        #expect(Signals.name(SIGTERM) == "TERM" && Signals.name(SIGUSR2) == "USR2" && Signals.name(0) == nil)
    }

    @Test func stoppedIsNeitherSuccessNorFailure() {
        let stopped = Self.done(1, 143, signal: SIGTERM), old = Self.done(2, 143), crash = Self.done(3, 139, signal: SIGSEGV)
        #expect(stopped.stopped && !stopped.failed)
        #expect(old.stopped && !old.failed, "history written before the signal was recorded")
        #expect(!crash.stopped && crash.failed)
        #expect(!Self.done(4, 0).stopped && !Self.done(4, 0).failed)
        #expect(!Self.done(5, nil).stopped && !Self.done(5, nil).failed, "cancelled")
        #expect(!Self.done(6, 65).stopped && Self.done(6, 65).failed)
        #expect(!Self.done(7, -1).stopped && Self.done(7, -1).failed)
        #expect(!Self.done(8, Format.timeRanOut).stopped && Self.done(8, Format.timeRanOut).failed)
        #expect(Format.status(stopped) == "stopped (SIGTERM)" && Format.status(crash) == "failed (SIGSEGV)")
    }

    /// The text of xq status and xq history, and what xq cancel says of a job that has ended
    @Test func linesSayStopped() {
        let d = Self.done(12, 143, signal: SIGTERM)
        #expect(Format.historyLine(d).contains("  stopped (SIGTERM)  1 min  Widgets tests (Widgets)"))
        var s = State()
        s.history = [d]
        #expect(Control.missing(12, in: s) == "#12 Widgets tests has already ended: stopped (SIGTERM) (see xq history)")
    }

    /// The JSON keeps the number and adds the signal's name; stopped only when it was stopped
    @Test func json() throws {
        let stopped = StatusReport.DoneInfo(Self.done(1, 143, signal: SIGTERM))
        #expect(stopped.result == "stopped (SIGTERM)" && stopped.exitStatus == 143 && stopped.signal == "TERM" && stopped.stopped == true)
        let read = StatusReport.DoneInfo(Self.done(2, 130))
        #expect(read.signal == "INT" && read.stopped == true)
        let crash = StatusReport.DoneInfo(Self.done(3, 139, signal: SIGSEGV))
        #expect(crash.result == "failed (SIGSEGV)" && crash.signal == "SEGV" && crash.stopped == nil)
        let failed = StatusReport.DoneInfo(Self.done(4, 65))
        #expect(failed.signal == nil && failed.stopped == nil)
        let cancelled = StatusReport.DoneInfo(Self.done(5, nil))
        #expect(cancelled.signal == nil && cancelled.stopped == nil && cancelled.exitStatus == nil)

        let object = try #require(JSONSerialization.jsonObject(with: Data(try StatusReport.text(stopped).utf8)) as? [String: Any])
        #expect(object["exitStatus"] as? Int == 143 && object["signal"] as? String == "TERM" && object["stopped"] as? Bool == true)
        let plain = try #require(JSONSerialization.jsonObject(with: Data(try StatusReport.text(failed).utf8)) as? [String: Any])
        #expect(plain["signal"] == nil && plain["stopped"] == nil)
    }

    /// History written before xq recorded the signal still decodes; the signal is kept once recorded
    @Test func historyDecodes() throws {
        let old = #"{"history":[{"id":3,"label":"MyApp tests","project":"MyApp","status":143,"ended":"2026-12-12T09:30:00Z"}]}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let s = try d.decode(State.self, from: Data(old.utf8))
        #expect(s.history.first?.signal == nil && s.history.first.map(Format.status) == "stopped (SIGTERM)")

        var state = State()
        let job = Job(id: 4, label: "MyApp tests", cwd: "/Users/u/MyApp", argv: ["xcodebuild"], wrapperPid: 1, sims: [])
        state.jobs = [job]
        Scheduler.finish(4, status: 143, signal: SIGTERM, in: &state, now: Self.then)
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        let again = try d.decode(State.self, from: e.encode(state))
        #expect(again.history.last?.signal == SIGTERM && again.history.last?.status == 143)
    }
}
