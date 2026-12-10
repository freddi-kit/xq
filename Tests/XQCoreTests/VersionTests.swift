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

    /// brew upgrade installs into a new keg and points <prefix>/opt/xq at it; the old keg may stay or be removed
    @Test func noticesAHomebrewUpgrade() async throws {
        let fm = FileManager.default
        let prefix = fm.temporaryDirectory.appendingPathComponent("xq-brew-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: prefix) }
        func keg(_ v: String) throws -> URL {
            let bin = prefix.appendingPathComponent("Cellar/xq/\(v)/bin")
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try Data("xq \(v)".utf8).write(to: bin.appendingPathComponent("xq"))
            return prefix.appendingPathComponent("Cellar/xq/\(v)")
        }
        let opt = prefix.appendingPathComponent("opt/xq")
        try fm.createDirectory(at: opt.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = try keg("1.0.0")
        try fm.createSymbolicLink(atPath: opt.path, withDestinationPath: "../Cellar/xq/1.0.0")
        let running = old.appendingPathComponent("bin/xq").path
        #expect(InstalledCheck.installed(for: running).hasSuffix("/Cellar/xq/1.0.0/bin/xq"))
        #expect(InstalledCheck.installed(for: "/Users/u/.local/bin/xq") == "/Users/u/.local/bin/xq")

        let check = InstalledCheck(path: running, version: "1.0.0") { path in path.contains("1.1.0") ? "1.1.0" : "1.0.0" }
        #expect(await check.replacedBy() == nil)
        // The old keg stays
        _ = try keg("1.1.0")
        try fm.removeItem(at: opt)
        try fm.createSymbolicLink(atPath: opt.path, withDestinationPath: "../Cellar/xq/1.1.0")
        #expect(await check.replacedBy() == "1.1.0")
        // or is removed (brew cleanup)
        try fm.removeItem(at: old)
        #expect(await check.replacedBy() == "1.1.0")
        #expect(try #require(await check.note()).contains("now 1.1.0"))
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
