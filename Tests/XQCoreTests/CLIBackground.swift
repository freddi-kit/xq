import Foundation
import Testing
@testable import XQCore

/// An xq (or a shell) started by a CLI test that runs while the test goes on: a waiter, a job that runs for a while.
/// Its stdout and stderr go to files, so the test can read what it said so far
final class Background {
    let process: Process
    let outURL: URL
    let errURL: URL

    init(_ process: Process, out: URL, err: URL) {
        self.process = process
        outURL = out
        errURL = err
    }

    var pid: Int32 { process.processIdentifier }
    var out: String { (try? String(contentsOf: outURL, encoding: .utf8)) ?? "" }
    var err: String { (try? String(contentsOf: errURL, encoding: .utf8)) ?? "" }

    func signal(_ sig: Int32) { kill(process.processIdentifier, sig) }

    /// Waits for it to exit and returns its status (fails the test, and stops it, if it runs longer than seconds)
    @discardableResult
    func finish(seconds: Double = 20) -> Int32 {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning {
            Issue.record("still running after \(seconds) s: \(process.arguments ?? [])\n\(err)")
            stop()
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Stops it if it still runs (SIGTERM: a waiting xq withdraws, a running xq run passes it to its command)
    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
}

extension CLI {
    /// The built xq, for shell scripts that run it themselves ($XQ)
    var xq: String { MCPStdioTests.xq ?? "xq" }

    /// Starts an executable with the CLI's environment (and XQ set to the built xq), its output going to files
    func launch(_ executable: String, _ args: [String], env extra: [String: String] = [:], cwd: URL? = nil) throws -> Background {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.environment = environment(extra.merging(["XQ": xq]) { a, _ in a })
        p.currentDirectoryURL = cwd ?? home
        let name = UUID().uuidString
        let out = home.appendingPathComponent("\(name).out"), err = home.appendingPathComponent("\(name).err")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        FileManager.default.createFile(atPath: err.path, contents: nil)
        p.standardOutput = try FileHandle(forWritingTo: out)
        p.standardError = try FileHandle(forWritingTo: err)
        p.standardInput = FileHandle.nullDevice
        try p.run()
        return Background(p, out: out, err: err)
    }

    /// Starts xq in the background
    func background(_ args: [String], env: [String: String] = [:], cwd: URL? = nil) throws -> Background {
        try launch(xq, args, env: env, cwd: cwd)
    }

    /// Runs a shell script (not under xq) to its end. The script runs the built xq as "$XQ"
    func shell(_ script: String, env: [String: String] = [:], cwd: URL? = nil, seconds: Double = 60) throws -> Result {
        let b = try launch("/bin/sh", ["-c", Self.ownShell(script)], env: env, cwd: cwd)
        let status = b.finish(seconds: seconds)
        return Result(status: status, out: b.out, err: b.err)
    }

    /// Lends a simulator (not booted) to another shell, which exits at once. A loan without an owner lasts its
    /// minutes and stays that shell's: one taken by this test's process would be used as it is by every xq this
    /// test starts (Turn.loansAbove), so nothing would wait for it. Returns its number
    func lendElsewhere(_ sim: String, label: String, owner: Int32? = nil) throws -> Int {
        let r = try shell(#""$XQ" sim take "$SIM" -l "$LABEL" --no-boot --no-wait"# + (owner.map { " --owner \($0)" } ?? ""),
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
