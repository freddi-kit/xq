import Foundation
import os
import Subprocess
import XQCore

/// Messages for the person running xq go to stderr with a "[xq]" prefix, so they never mix with a command's stdout.
/// Each one is also kept in the unified log (category cli), so `xq log` shows what every xq said.
func say(_ s: String) {
    Log.cli.info("\(s, privacy: .public)")
    FileHandle.standardError.write(Data(("[xq] " + s + "\n").utf8))
}

/// The command's result, the part scripts read (status, lists, a UDID, a path), goes to stdout.
/// It is the only way xq writes to stdout (no print), and each line is kept in the unified log at debug level
func output(_ s: String) {
    Log.cli.debug("output: \(s, privacy: .public)")
    FileHandle.standardOutput.write(Data((s + "\n").utf8))
}

/// The JSON of --json (pretty, keys sorted), or a failure if it cannot be written
func jsonText(_ value: some Encodable) -> String {
    do { return try StatusReport.text(value) } catch { fail("cannot write the JSON: \(error)") }
}

func fail(_ s: String, code: Int32 = 2) -> Never {
    Log.cli.error("\(s, privacy: .public) (exit \(code, privacy: .public))")
    FileHandle.standardError.write(Data(("[xq] " + s + "\n").utf8))
    exit(code)
}

/// Update the shared state under its lock, or stop if it cannot be written.
func update<T>(_ body: (inout State) throws -> T) -> T {
    do { return try Store.update(body) } catch {
        Log.queue.error("cannot write the state: \(String(describing: error), privacy: .public)")
        fail("cannot write the state: \(error)")
    }
}

/// A short label for a command when --label is not given: "xcodebuild MyApp test", "uitest.sh iPhone 17e".
func defaultLabel(_ argv: [String]) -> String {
    let cmd = (argv[0] as NSString).lastPathComponent
    var parts = [cmd]
    if let i = argv.firstIndex(of: "-scheme"), i + 1 < argv.count { parts.append(argv[i + 1]) }
    let actions = ["build", "test", "test-without-building", "build-for-testing", "archive", "clean", "analyze"]
    if let a = argv.last(where: actions.contains) { parts.append(a) }
    if cmd.hasSuffix(".sh"), argv.count > 1 { parts.append(contentsOf: argv.dropFirst().prefix(2)) }
    return parts.joined(separator: " ")
}

/// The running command of `xq run`, and signal forwarding.
final class Runner: @unchecked Sendable {
    private let lock = NSLock()
    /// pid of the running command (nil when it has finished)
    private var child: Int32?
    var jobId = 0
    /// While still waiting, a signal calls this instead of withdrawing the job jobId (xq sim take: get out of line)
    var withdraw: (@Sendable () -> Void)?
    var sources: [DispatchSourceSignal] = []

    var childPid: Int32? {
        get { lock.withLock { child } }
        set { lock.withLock { child = newValue } }
    }

    /// On a signal: forward it to the command and its descendants while it runs; while still waiting, withdraw the job and exit.
    func install() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler { [unowned self] in self.handle(sig) }
            src.resume()
            sources.append(src)
        }
    }

    /// Stop handling signals (xq take, once the turn belongs to its owner)
    func uninstall() {
        for src in sources { src.cancel() }
        sources = []
        for sig in [SIGINT, SIGTERM, SIGHUP] { signal(sig, SIG_DFL) }
    }

    func handle(_ sig: Int32) {
        let id = jobId
        if let pid = childPid {
            // reading ps is async, so forward from a Task
            Task {
                let all = await ProcTable.current().descendants(of: pid).reversed().map(\.pid) + [pid]
                for p in all { kill(p, sig) }
                let pids = all.map(String.init).joined(separator: " ")
                Log.queue.notice("#\(id, privacy: .public): forwarded signal \(sig, privacy: .public) to pids \(pids, privacy: .public)")
            }
            return
        }
        Log.queue.notice("#\(id, privacy: .public): signal \(sig, privacy: .public) while waiting, withdrawing")
        if let withdraw {
            withdraw()
        } else {
            update { Scheduler.finish(jobId, status: nil, in: &$0) }
        }
        say("withdrew #\(jobId)")
        exit(128 + sig)
    }
}

/// Run a command until it exits (swift-subprocess; xq's own stdin/stdout/stderr are handed over as they are).
/// Returns the exit code, or 128 + signal.
func spawn(_ argv: [String], env: [String: String], nice: Int32, runner: Runner, started: ((Int32) -> Void)? = nil) async -> Int32 {
    await spawnEnded(argv, env: env, nice: nice, runner: runner, started: started).status
}

/// How a command ended: its exit code (128 + signal when a signal killed it), and that signal
struct Ended {
    var status: Int32
    var signal: Int32?
}

/// spawn, telling also the signal the command was killed by
func spawnEnded(_ argv: [String], env: [String: String], nice: Int32, runner: Runner,
                started: ((Int32) -> Void)? = nil) async -> Ended {
    let exe: Executable = nice > 0 ? .path("/usr/bin/nice") : .path("/usr/bin/env")
    let args = nice > 0 ? ["-n", "\(nice)"] + argv : argv
    defer { runner.childPid = nil }
    do {
        let r = try await Subprocess.run(exe, arguments: Arguments(args), environment: Shell.environment(env),
                                         input: .currentStandardInput, output: .currentStandardOutput,
                                         error: .currentStandardError) { execution in
            let pid = execution.processIdentifier.value
            runner.childPid = pid
            started?(pid)
        }
        switch r.terminationStatus {
        case .exited(let code): return Ended(status: code)
        case .signaled(let sig): return Ended(status: 128 + sig, signal: sig)
        }
    } catch {
        Log.queue.error("cannot run \(argv.first ?? "", privacy: .public): \(String(describing: error), privacy: .public)")
        say("cannot run the command: \(error)")
        return Ended(status: 127)
    }
}
