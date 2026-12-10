import Foundation
import Subprocess
import System
import Testing
@testable import XQCore

/// A child process started by a test (an xq, a shell, a sleep), through swift-subprocess as xq itself runs commands.
/// Its stdout and stderr go to files, so the test can read what it said so far and never waits for a pipe to reach
/// its end. Its exit is awaited without holding a thread
final class Background: Sendable {
    let pid: Int32
    let arguments: [String]
    let outURL: URL
    let errURL: URL
    private let status: Task<Int32, Never>
    private let ended: Ended

    /// Set once the process has exited
    final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var value: Bool { lock.withLock { done } }
        func set() { lock.withLock { done = true } }
    }

    struct CannotLaunch: Error { let executable: String }

    private init(pid: Int32, arguments: [String], out: URL, err: URL, status: Task<Int32, Never>, ended: Ended) {
        self.pid = pid
        self.arguments = arguments
        outURL = out
        errURL = err
        self.status = status
        self.ended = ended
    }

    /// Starts the executable, its output going to new files in folder, and returns once it runs
    static func launch(_ executable: String, _ args: [String], env: [String: String], cwd: URL,
                       output folder: URL) async throws -> Background {
        let name = UUID().uuidString
        let outURL = folder.appendingPathComponent("\(name).out"), errURL = folder.appendingPathComponent("\(name).err")
        let out = try FileDescriptor.open(FilePath(outURL.path), .writeOnly, options: [.create, .truncate],
                                          permissions: [.ownerReadWrite])
        let err = try FileDescriptor.open(FilePath(errURL.path), .writeOnly, options: [.create, .truncate],
                                          permissions: [.ownerReadWrite])
        let ended = Ended()
        let (pids, started) = AsyncStream.makeStream(of: Int32.self)
        let status = Task<Int32, Never> {
            defer {
                ended.set()
                started.finish()
            }
            do {
                let r = try await Subprocess.run(.path(FilePath(executable)), arguments: Arguments(args),
                                                 environment: Shell.environment(env), workingDirectory: FilePath(cwd.path),
                                                 input: .none, output: .fileDescriptor(out, closeAfterSpawningProcess: true),
                                                 error: .fileDescriptor(err, closeAfterSpawningProcess: true)) { execution in
                    started.yield(execution.processIdentifier.value)
                }
                switch r.terminationStatus {
                case .exited(let code): return code
                case .signaled(let sig): return 128 + sig
                }
            } catch {
                return -1
            }
        }
        for await pid in pids {
            return Background(pid: pid, arguments: [executable] + args, out: outURL, err: errURL, status: status, ended: ended)
        }
        throw CannotLaunch(executable: executable)
    }

    var out: String { (try? String(contentsOf: outURL, encoding: .utf8)) ?? "" }
    var err: String { (try? String(contentsOf: errURL, encoding: .utf8)) ?? "" }
    var isRunning: Bool { !ended.value }

    func signal(_ sig: Int32) {
        if isRunning { kill(pid, sig) }
    }

    /// Whether it exits within seconds
    func exits(within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while isRunning, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return !isRunning
    }

    /// Waits for it to exit and returns its status: the exit code, or 128 + the signal (fails the test, and stops
    /// it, if it runs longer than seconds)
    @discardableResult
    func finish(seconds: Double = 20) async -> Int32 {
        if await !exits(within: seconds) {
            Issue.record("still running after \(seconds) s: \(arguments)\n\(err)")
            stop()
        }
        return await status.value
    }

    /// Stops it if it still runs: SIGTERM now (a waiting xq withdraws, a running xq run passes it to its command),
    /// SIGKILL if it still runs 10 s later. It does not wait, so that defer can call it
    func stop() {
        guard isRunning else { return }
        kill(pid, SIGTERM)
        Task {
            if await !exits(within: 10) { kill(pid, SIGKILL) }
        }
    }

    /// Removes its output files
    func remove() {
        try? FileManager.default.removeItem(at: outURL)
        try? FileManager.default.removeItem(at: errURL)
    }
}

extension CLI {
    /// The built xq, for shell scripts that run it themselves ($XQ)
    var xq: String { MCPStdioTests.xq ?? "xq" }

    /// Starts an executable with the CLI's environment (and XQ set to the built xq), its output going to files
    func launch(_ executable: String, _ args: [String], env extra: [String: String] = [:],
                cwd: URL? = nil) async throws -> Background {
        try await Background.launch(executable, args, env: environment(extra.merging(["XQ": xq]) { a, _ in a }),
                                    cwd: cwd ?? home, output: output)
    }

    /// Starts xq in the background
    func background(_ args: [String], env: [String: String] = [:], cwd: URL? = nil) async throws -> Background {
        try await launch(xq, args, env: env, cwd: cwd)
    }

    /// Runs a shell script (not under xq) to its end. The script runs the built xq as "$XQ"
    func shell(_ script: String, env: [String: String] = [:], cwd: URL? = nil, seconds: Double = 60) async throws -> Result {
        let b = try await launch("/bin/sh", ["-c", Self.ownShell(script)], env: env, cwd: cwd)
        let status = await b.finish(seconds: seconds)
        return Result(status: status, out: b.out, err: b.err)
    }

    /// Lends a simulator (not booted) to another shell, which exits at once. A loan without an owner lasts its
    /// minutes and stays that shell's: one taken by this test's process would be used as it is by every xq this
    /// test starts (Turn.loansAbove), so nothing would wait for it. Returns its number
    func lendElsewhere(_ sim: String, label: String, owner: Int32? = nil) async throws -> Int {
        let r = try await shell(#""$XQ" sim take "$SIM" -l "$LABEL" --no-boot --no-wait"# + (owner.map { " --owner \($0)" } ?? ""),
                          env: ["SIM": sim, "LABEL": label])
        #expect(r.status == 0, "\(r.err)")
        return try #require(Self.loanNumber(r.err), "\(r.err)")
    }

    /// The state in the scratch home
    func state() -> State { Store.$home.withValue(home) { Store.readState() } }

    /// Changes the state in the scratch home, as another xq would
    func edit(_ body: (inout State) -> Void) throws {
        try Store.$home.withValue(home) { try Store.update { body(&$0) } }
    }

    /// A folder in the scratch home to run in (its name is the project's name)
    func folder(_ name: String) throws -> URL {
        let url = home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The script, so that the shell stays its commands' parent: sh -c runs a lone command with exec, which would
    /// make this test's process the parent of xq (and the shell of its loans)
    static func ownShell(_ script: String) -> String { script + "\nexit $?" }

    /// The number in "Return it with:xq sim give 12" (xq sim take)
    static func loanNumber(_ err: String) -> Int? {
        guard let r = err.range(of: "xq sim give ") else { return nil }
        return Int(err[r.upperBound...].prefix { $0.isNumber })
    }
}
