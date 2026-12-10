import Foundation
import Testing
@testable import XQCore

/// Runs the built `xq` command as a child process, as a person or a script does, in a scratch XQ_HOME with fake
/// simulators (XQ_FAKE_SIMULATORS), so that no test touches the real queue or a real simulator
struct CLI {
    /// The scratch folder: XQ_HOME (config.json and the state) and the fake simulators
    let home: URL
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
    static let fakeSims: [(udid: String, name: String, runtime: String, booted: Bool)] = [
        ("AAAA1111-0000-0000-0000-000000000001", "iPhone 17e", "com.apple.CoreSimulator.SimRuntime.iOS-27-0", false),
        ("AAAA2222-0000-0000-0000-000000000002", "iPhone 17e", "com.apple.CoreSimulator.SimRuntime.iOS-26-2", false),
        ("BBBB1111-0000-0000-0000-000000000003", "iPad Pro 11-inch (M5)", "com.apple.CoreSimulator.SimRuntime.iOS-27-0", true),
    ]

    /// A new scratch home. config: the contents of config.json (watch nothing, so that xcodebuild runs outside the
    /// test do not count)
    init(config: String = #"{"watch": ["no-such-process"]}"#) throws {
        let fm = FileManager.default
        home = fm.temporaryDirectory.appendingPathComponent("xq-cli-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: home.appendingPathComponent("config.json"))
        var devices: [String: [[String: Any]]] = [:]
        for s in Self.fakeSims {
            devices[s.runtime, default: []].append(["udid": s.udid, "name": s.name, "state": s.booted ? "Booted" : "Shutdown",
                                                     "isAvailable": true])
        }
        try JSONSerialization.data(withJSONObject: ["devices": devices]).write(to: simsFile)
    }

    func remove() { try? FileManager.default.removeItem(at: home) }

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
    func run(_ args: [String], env extra: [String: String] = [:], cwd: URL? = nil, seconds: Double = 60) throws -> Result {
        let xq = try #require(MCPStdioTests.xq, "the xq command is built next to the tests")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: xq)
        p.arguments = args
        p.environment = environment(extra)
        p.currentDirectoryURL = cwd ?? home
        p.standardInput = FileHandle.nullDevice
        let r = try Capture.run(p, seconds: seconds)
        if !r.finished { Issue.record("xq \(args.joined(separator: " ")) did not finish within \(seconds) s") }
        return Result(status: r.status, out: r.out, err: r.err)
    }

    /// Starts xq without waiting (a job that runs for a while, or a waiter). Stop it with terminate()
    func start(_ args: [String], env extra: [String: String] = [:], cwd: URL? = nil) throws -> Process {
        let xq = try #require(MCPStdioTests.xq, "the xq command is built next to the tests")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: xq)
        p.arguments = args
        p.environment = environment(extra)
        p.currentDirectoryURL = cwd ?? home
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        return p
    }

    /// Waits until the condition holds (polling the state through the CLI or the files), or fails the test
    func eventually(_ what: String, seconds: Double = 20, _ condition: () throws -> Bool) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if try condition() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Issue.record("timed out waiting for: \(what)")
    }

}

/// Runs a child with its output in files, and waits for it to exit. Reading a pipe to its end does not work here:
/// on CI (macOS 26) the end never came while a long-lived child of another test, started at the same moment, held a
/// copy of the write end, even with the pipe close-on-exec
enum Capture {
    struct Output {
        var status: Int32
        var out: String
        var err: String
        /// false: it ran past the time limit and was stopped
        var finished: Bool
    }

    static func run(_ p: Process, seconds: Double = 60) throws -> Output {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("xq-output-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let outURL = dir.appendingPathComponent("out"), errURL = dir.appendingPathComponent("err")
        fm.createFile(atPath: outURL.path, contents: nil)
        fm.createFile(atPath: errURL.path, contents: nil)
        p.standardOutput = try FileHandle(forWritingTo: outURL)
        p.standardError = try FileHandle(forWritingTo: errURL)
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()
        let finished = exited.wait(timeout: .now() + seconds) == .success
        if !finished { p.terminate() }
        p.waitUntilExit()
        return Output(status: p.terminationStatus,
                      out: String(decoding: (try? Data(contentsOf: outURL)) ?? Data(), as: UTF8.self),
                      err: String(decoding: (try? Data(contentsOf: errURL)) ?? Data(), as: UTF8.self),
                      finished: finished)
    }
}

extension Pipe {
    /// A pipe that other child processes do not inherit (close-on-exec), for the MCP tests that talk to `xq mcp`.
    /// The child it is given to still gets its end. To wait for a child's output, use Capture, not a pipe
    static func unshared() -> Pipe {
        let pipe = Pipe()
        for h in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { _ = fcntl(h.fileDescriptor, F_SETFD, FD_CLOEXEC) }
        return pipe
    }
}

/// The harness itself: fake simulators are listed, booted and given back without simctl
@Suite(.serialized) struct CLIHarnessTests {
    @Test func fakeSimulatorsAreListedBorrowedAndBooted() throws {
        let cli = try CLI()
        defer { cli.remove() }
        let list = try cli.run(["sim", "list"])
        #expect(list.status == 0)
        #expect(list.out.contains("iPhone 17e (iOS 27.0) AAAA1111") && list.out.contains("iPad Pro 11-inch (M5)"))

        // By name, the newest OS wins; borrowing boots it (in the file only)
        let take = try cli.run(["sim", "take", "iPhone 17e", "--label", "harness", "--no-wait"])
        #expect(take.status == 0, "\(take.err)")
        #expect(take.out.trimmingCharacters(in: .whitespacesAndNewlines) == "AAAA1111-0000-0000-0000-000000000001")
        #expect(cli.booted("AAAA1111-0000-0000-0000-000000000001"))
        #expect(!cli.booted("AAAA2222-0000-0000-0000-000000000002"))

        let give = try cli.run(["sim", "give", "AAAA1111"])
        #expect(give.status == 0, "\(give.err)")
        #expect(give.err.contains("returned iPhone 17e"))
    }
}
