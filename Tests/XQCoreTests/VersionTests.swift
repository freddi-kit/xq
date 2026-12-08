import Foundation
import Testing
@testable import XQCore

/// A long-running xq (xq mcp) notices when xq is reinstalled
@Suite struct InstalledCheckTests {
    @Test func noticesAReplacedExecutable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("xq-version-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("xq")
        try Data("old".utf8).write(to: exe)

        let probes = Probes()
        let check = InstalledCheck(path: exe.path, version: "1.0.0") { _ in await probes.next() }
        #expect(await check.replacedBy() == nil)
        #expect(await check.note() == nil)

        // install.sh writes a new file and moves it in place
        let new = dir.appendingPathComponent(".xq.new")
        try Data("newer".utf8).write(to: new)
        _ = try FileManager.default.replaceItemAt(exe, withItemAt: new)
        #expect(await check.replacedBy() == "1.1.0")
        let note = try #require(await check.note())
        #expect(note.contains("version 1.0.0") && note.contains("now 1.1.0") && note.contains("Restart the MCP server"))
        #expect(!note.contains("\u{2026}"))
        // The installed version is read once per file
        #expect(await probes.count == 1)
    }

    @Test func statusShowsTheVersion() async {
        let snap = await Snapshot.make(state: State(), config: Config(), procs: ProcTable([]), sims: [],
                                       resources: AdmitHoldTests.roomy, now: Date())
        let current = XQMCP.status(snap, history: 0)
        #expect(current.text.hasPrefix("xq \(XQVersion.current) (MCP server)\n"))
        #expect(current.json["version"] as? String == XQVersion.current)
        #expect(current.json["restartNeeded"] as? Bool == false)
        let stale = XQMCP.status(snap, history: 0, installed: "9.9.9")
        #expect(stale.text.contains("reinstalled since it started (now 9.9.9): restart the MCP server"))
        #expect(stale.json["installedVersion"] as? String == "9.9.9" && stale.json["restartNeeded"] as? Bool == true)
    }
}

/// Answers of the fake xq --version, counted
actor Probes {
    var count = 0
    func next() -> String? {
        count += 1
        return "1.1.0"
    }
}
