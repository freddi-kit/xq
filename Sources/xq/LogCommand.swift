import ArgumentParser
import Foundation
import XQCore

struct LogCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "log",
        abstract: "Show xq's own log (unified logging, subsystem \(Log.mainSubsystem)).",
        discussion: """
            Without options, shows the last hour. With --follow, shows new entries as they come (Ctrl-C to stop).
            Categories: \(Log.categories.joined(separator: ", ")).

            macOS keeps info and debug entries in memory only, so `xq log` may not show older ones. \
            To keep them on disk too:
              sudo log config --subsystem \(Log.subsystem) --mode "level:debug,persist:debug"

            Examples:
              xq log --last 10m
              xq log -f --category tidy
            """)

    @Flag(name: [.customLong("follow"), .customShort("f")], help: "Show new entries as they come (log stream).")
    var follow = false

    @Option(help: "How far back to show: a number with s, m, h or d (10m, 2h), or \"boot\".")
    var last: String?

    @Option(help: "Only this category (\(Log.categories.joined(separator: ", "))).")
    var category: String?

    func validate() throws {
        if let last {
            if follow { throw ValidationError("--last does not work with --follow") }
            if !Log.validLast(last) { throw ValidationError("--last must be a number with s, m, h or d (10m, 2h), or \"boot\": \(last)") }
        }
        if let category, !Log.categories.contains(category) {
            throw ValidationError("unknown category: \(category) (\(Log.categories.joined(separator: ", ")))")
        }
    }

    func run() async throws {
        let args = Log.viewerArguments(follow: follow, last: last ?? "1h", category: category)
        let env = ProcessInfo.processInfo.environment
        throw ExitCode(await spawn(["/usr/bin/log"] + args, env: env, nice: 0, runner: Runner()))
    }
}
