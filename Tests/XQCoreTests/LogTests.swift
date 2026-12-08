import Foundation
import OSLog
import Testing
@testable import XQCore

@Suite struct LogTests {
    @Test func viewerArguments() {
        #expect(Log.subsystem == "io.github.freddi-kit.xq.tests", "tests keep out of the real log")
        #expect(Log.mainSubsystem == "io.github.freddi-kit.xq")
        let sub = Log.subsystem
        #expect(Log.viewerArguments(follow: false) == [
            "show", "--predicate", "subsystem == \"\(sub)\"", "--last", "1h", "--info", "--debug", "--style", "compact",
        ])
        #expect(Log.viewerArguments(follow: true, category: "tidy") == [
            "stream", "--predicate", "subsystem == \"\(sub)\" AND category == \"tidy\"", "--level", "debug", "--style", "compact",
        ])
        #expect(Log.viewerArguments(follow: false, last: "10m").contains("10m"))
    }

    @Test func lastValues() {
        for ok in ["10m", "2h", "1d", "30s", "90", "boot"] { #expect(Log.validLast(ok), "\(ok)") }
        for bad in ["", "h", "2 h", "1w", "-1h", "1h; rm"] { #expect(!Log.validLast(bad), "\(bad)") }
    }

    /// With a real process table, tidy logs each removed job and lease, and each job it keeps because kill(pid, 0)
    /// says the process is alive (this used to go to tidy.log)
    @Test func tidyLogsRemovalsAndKeptJobs() async throws {
        let since = Date()
        let dead = try #require(Self.deadPid())
        let me = getpid()
        let tag = UUID().uuidString.prefix(8)
        let old = since.addingTimeInterval(-10)
        var table = ProcTable([Proc(pid: 1, ppid: 0, args: "launchd")], taken: since)
        table.real = true
        var s = State()
        s.jobs = [
            Job(id: 1, label: "gone-\(tag)", cwd: "/w/p", argv: ["x"], wrapperPid: dead, sims: [], created: old),
            Job(id: 2, label: "alive-\(tag)", cwd: "/w/q", argv: ["x"], wrapperPid: me, sims: [], created: old),
        ]
        s.leases = [Lease(udid: "S9", name: "iPhone", label: "lease-\(tag)", since: old, ownerPid: dead)]

        #expect(Scheduler.tidy(&s, procs: table).map(\.id) == [1])
        #expect(s.jobs.map(\.id) == [2], "a process that is alive but missing from ps is kept")
        #expect(s.leases.isEmpty)

        // The log store can lag a little behind
        var lines: [String] = []
        for _ in 0..<20 {
            lines = try Self.messages(category: "tidy", since: since)
            if lines.contains(where: { $0.contains("lease-\(tag)") }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(lines.contains { $0.contains("removed #1 gone-\(tag)") && $0.contains("xq run pid \(dead)") })
        #expect(lines.contains { $0.contains("lease-\(tag)") && $0.contains("owner pid \(dead) is gone") })
        #expect(lines.contains { $0.contains("kept pid \(me)") && $0.contains("alive") })
    }

    /// Messages this process logged in one category since a date
    static func messages(category: String, since: Date) throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let predicate = NSPredicate(format: "subsystem == %@ AND category == %@", Log.subsystem, category)
        return try store.getEntries(at: store.position(date: since.addingTimeInterval(-1)), matching: predicate)
            .compactMap { ($0 as? OSLogEntryLog)?.composedMessage }
    }

    /// A pid that no process has right now
    static func deadPid() -> Int32? {
        (Int32(90_000)...Int32(99_000)).first { kill($0, 0) == -1 && errno == ESRCH }
    }
}
