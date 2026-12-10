import Foundation
import Testing
@testable import XQCore

/// Runs the built `xq` command as a child process, as a person or a script does, in a scratch XQ_HOME with fake
/// simulators (XQ_FAKE_SIMULATORS), so that no test touches the real queue or a real simulator
struct CLI {
    /// The scratch folder: XQ_HOME (config.json and the state) and the fake simulators
    let home: URL
    /// Where the output of the children goes: outside the home, which a test may make read-only
    let output: URL
    /// The file XQ_FAKE_SIMULATORS names
    var simsFile: URL { home.appendingPathComponent("simulators.json") }

    struct Result {
        var status: Int32
        var out: String
        var err: String
        /// stdout and stderr together, for checks that do not care which
        var all: String { out + err }
    }

    /// The fake simulators of every CLI test: two iPhones (one on an older OS with the same name) and an iPad
    static let fakeSims: [FakeSim] = [
        ("AAAA1111-0000-0000-0000-000000000001", "iPhone 17e", "com.apple.CoreSimulator.SimRuntime.iOS-27-0", false),
        ("AAAA2222-0000-0000-0000-000000000002", "iPhone 17e", "com.apple.CoreSimulator.SimRuntime.iOS-26-2", false),
        ("BBBB1111-0000-0000-0000-000000000003", "iPad Pro 11-inch (M5)", "com.apple.CoreSimulator.SimRuntime.iOS-27-0", true),
    ]

    typealias FakeSim = (udid: String, name: String, runtime: String, booted: Bool)

    /// A booted iPad with a UDID of its own, for tests of idle shutdown: xq counts a process whose arguments hold a
    /// simulator's UDID as using it, and other tests running at the same time pass the shared UDIDs to their xq
    static func lonePad() -> FakeSim {
        (UUID().uuidString, "iPad Pro 11-inch (M5)", "com.apple.CoreSimulator.SimRuntime.iOS-27-0", true)
    }

    /// A new scratch home. config: the contents of config.json (watch nothing, so that xcodebuild runs outside the
    /// test do not count). sims: the fake simulators
    init(config: String = #"{"watch": ["no-such-process"]}"#, sims: [FakeSim] = fakeSims) throws {
        let fm = FileManager.default
        home = fm.temporaryDirectory.appendingPathComponent("xq-cli-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        output = home.appendingPathExtension("output")
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: home.appendingPathComponent("config.json"))
        var devices: [String: [[String: Any]]] = [:]
        for s in sims {
            devices[s.runtime, default: []].append(["udid": s.udid, "name": s.name, "state": s.booted ? "Booted" : "Shutdown",
                                                     "isAvailable": true])
        }
        try JSONSerialization.data(withJSONObject: ["devices": devices]).write(to: simsFile)
    }

    func remove() {
        try? FileManager.default.removeItem(at: home)
        try? FileManager.default.removeItem(at: output)
    }

    /// Whether the fake simulator is booted now
    func booted(_ udid: String) -> Bool {
        guard let data = try? Data(contentsOf: simsFile) else { return false }
        return Sims.parse(data).first { $0.udid == udid }?.booted ?? false
    }

    /// The environment of a child: this process's, without anything that would point xq elsewhere
    func environment(_ extra: [String: String]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XQ_") }
        env["XQ_HOME"] = home.path
        env["XQ_FAKE_SIMULATORS"] = simsFile.path
        for (k, v) in extra { env[k] = v }
        return env
    }

    /// Runs xq with these arguments and waits for it. cwd: the folder it runs in (the home by default)
    @discardableResult
    func run(_ args: [String], env extra: [String: String] = [:], cwd: URL? = nil, seconds: Double = 60) async throws -> Result {
        let b = try await background(args, env: extra, cwd: cwd)
        defer { b.remove() }
        let status = await b.finish(seconds: seconds)
        return Result(status: status, out: b.out, err: b.err)
    }

    /// Waits until the condition holds (polling the state through the CLI or the files), or fails the test
    func eventually(_ what: String, seconds: Double = 20, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("timed out waiting for: \(what)")
    }

}

extension Pipe {
    /// A pipe that other child processes do not inherit (close-on-exec), for the MCP tests that talk to `xq mcp`
    /// through Foundation's Process. The child it is given to still gets its end. To wait for a child's output, use
    /// Background (files, not a pipe)
    static func unshared() -> Pipe {
        let pipe = Pipe()
        for h in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { _ = fcntl(h.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        return pipe
    }
}

/// The harness itself: fake simulators are listed, booted and given back without simctl
@Suite(.serialized) struct CLIHarnessTests {
    @Test func fakeSimulatorsAreListedBorrowedAndBooted() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let list = try await cli.run(["sim", "list"])
        #expect(list.status == 0)
        #expect(list.out.contains("iPhone 17e (iOS 27.0) AAAA1111") && list.out.contains("iPad Pro 11-inch (M5)"))

        // By name, the newest OS wins; borrowing boots it (in the file only)
        let take = try await cli.run(["sim", "take", "iPhone 17e", "--label", "harness", "--no-wait"])
        #expect(take.status == 0, "\(take.err)")
        #expect(take.out.trimmingCharacters(in: .whitespacesAndNewlines) == "AAAA1111-0000-0000-0000-000000000001")
        #expect(cli.booted("AAAA1111-0000-0000-0000-000000000001"))
        #expect(!cli.booted("AAAA2222-0000-0000-0000-000000000002"))

        let give = try await cli.run(["sim", "give", "AAAA1111"])
        #expect(give.status == 0, "\(give.err)")
        #expect(give.err.contains("returned iPhone 17e"))
    }
}
