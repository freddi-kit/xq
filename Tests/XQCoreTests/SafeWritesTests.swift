import Foundation
import Testing
@testable import XQCore

/// What xq must never write over or act on: a state file or a config file it cannot read, and a ps that gave no list
@Suite(.serialized) struct SafeWritesTests {
    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-safe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    /// A state file with a value this xq does not know (a newer xq wrote it) is left as it is: a change fails and
    /// says why, instead of starting from an empty state and losing the queue, the loans, the history and the numbers
    @Test func keepsAStateItCannotRead() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            try Store.update { s in
                s.jobs = [Job(id: 7, label: "MyApp UI tests", cwd: "/w/MyApp", argv: ["x"], wrapperPid: getpid(), sims: [])]
                s.nextId = 8
            }
            var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: Store.stateURL)) as? [String: Any])
            var jobs = try #require(object["jobs"] as? [[String: Any]])
            jobs[0]["phase"] = "paused"
            object["jobs"] = jobs
            let unreadable = try JSONSerialization.data(withJSONObject: object)
            try unreadable.write(to: Store.stateURL)

            #expect(throws: XQError.self) {
                try Store.update { s in s.nextId += 1 }
            }
            #expect(try Data(contentsOf: Store.stateURL) == unreadable, "the file is left as it was")
            do {
                try Store.update { _ in }
            } catch {
                #expect("\(error)".contains("cannot read \(Store.stateURL.path), so nothing was changed (jobs.0.phase: "), "\(error)")
                #expect("\(error)".contains("move the file away"))
            }
            // Reading for display shows an empty state, and writes nothing
            #expect(Store.readState().jobs.isEmpty)
            #expect(try Data(contentsOf: Store.stateURL) == unreadable)

            // No file at all is an empty state, as before
            try FileManager.default.removeItem(at: Store.stateURL)
            try Store.update { s in s.nextId = 3 }
            #expect(Store.readState().nextId == 3)
        }
    }

    /// Changing one key of a config file that is not valid JSON (a comma missing while it is edited by hand) is
    /// refused: writing the key alone would drop every other
    @Test func keepsAConfigItCannotRead() throws {
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        try Store.$home.withValue(home) {
            let url = Store.configURL(named: "default")
            let broken = Data("""
                {
                  "policy": "agent",
                  "slots": 1,
                  "policyOptions": {"coreLimit": 15}
                  "exclusiveDerivedData": false
                }

                """.utf8)
            try broken.write(to: url)
            #expect(throws: XQError.self) { try Policy.use("agent") }
            #expect(throws: XQError.self) { try Control.setMaxBootedSimulators(4, by: "test") }
            do {
                try Store.setConfigValue("slots", 2)
            } catch {
                #expect("\(error)" == "\(url.path) is not valid JSON: fix it first (nothing was changed)")
            }
            #expect(try Data(contentsOf: url) == broken)

            // Fixed, every other key is kept
            try Data(#"{"policy": "cores", "slots": 1, "policyOptions": {"coreLimit": 15}}"#.utf8).write(to: url)
            try Policy.use("agent")
            let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            #expect(object["policy"] as? String == "agent" && object["slots"] as? Int == 1)
            #expect((object["policyOptions"] as? [String: Any])?["coreLimit"] as? Int == 15)

            // A missing or empty file is a new one
            try Data(" \n".utf8).write(to: url)
            try Store.setConfigValue("slots", 2)
            #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["slots"] as? Int == 2)
            try FileManager.default.removeItem(at: url)
            try Store.setConfigValue("slots", 3)
            #expect((try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["slots"] as? Int == 3)
        }
    }

    /// A ps that gives no list (it could not be started, or ended without one) is no answer: asked again, then a
    /// `failed` table, never an empty one that says nothing runs
    @Test func psWithoutAListIsNoAnswer() async throws {
        let me = getpid()
        let list = "    1     0   10-00:00:00   0.0  1000 /sbin/launchd\n  \(me)     1   01:00   0.0  1000 xctest\n"
        actor Count {
            var n = 0
            func next() -> Int {
                n += 1
                return n
            }
        }

        // Never a list: three tries, then failed
        let tries = Count()
        let none = await ProcTable.current(ps: { _ = await tries.next(); return nil })
        #expect(none.failed && none.procs.isEmpty && !none.real)
        #expect(await tries.n == 3)
        // A list without this process in it is cut short or not ps's: failed too
        #expect(await ProcTable.current(attempts: 1, ps: { "    1     0   10-00:00:00   0.0  1000 /sbin/launchd\n" }).failed)
        // Fine on the second try
        let second = Count()
        let table = await ProcTable.current(ps: { await second.next() == 1 ? "" : list })
        #expect(!table.failed && table.real && table.alive(me) && table.alive(1))

        // Decisions wait until ps answers
        let late = Count()
        let answered = try await ProcTable.answered(retry: .milliseconds(10), ps: { await late.next() <= 4 ? nil : list })
        #expect(answered.alive(me) && !answered.failed)
        #expect(await late.n == 5)

        // A status names ps as late, and shows nothing as running outside xq
        var probes = XQCore.Probes()
        probes.processes = {
            var failed = ProcTable([])
            failed.failed = true
            return failed
        }
        probes.cpu = { Resources.current() }
        probes.simulators = { [] }
        let home = try scratch()
        defer { try? FileManager.default.removeItem(at: home) }
        let snap = await Store.$home.withValue(home) {
            await XQCore.Probes.$current.withValue(probes) { await Snapshot.take(sims: false, policy: false) }
        }
        #expect(snap.late.contains(.processes))
        #expect(!snap.idle, "xq sim tidy does not shut anything down on it")
    }
}
