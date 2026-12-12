import Foundation
import os

/// Unified logging (os.Logger). Read it with `xq log`, or with
/// `log stream --predicate 'subsystem == "io.github.freddi-kit.xq"' --level debug`.
/// Values are logged as public: this is a local developer tool, and the logs must be readable.
public enum Log {
    /// The subsystem of xq's entries. The docs and scripts use the same string
    public static let mainSubsystem = "io.github.freddi-kit.xq"

    /// Tests log to their own subsystem, so their fake jobs never show up in `xq log`
    public static let subsystem = ["xctest", "swiftpm-testing-helper"].contains(ProcessInfo.processInfo.processName)
        ? mainSubsystem + ".tests" : mainSubsystem

    /// Jobs: enqueued, waiting, started, finished, withdrawn, cancelled, signals
    public static let queue = Logger(subsystem: subsystem, category: "queue")
    /// Clean-up of dead jobs and stale leases
    public static let tidy = Logger(subsystem: subsystem, category: "tidy")
    /// Simulator leases, boot and shutdown
    public static let sims = Logger(subsystem: subsystem, category: "sims")
    /// Policy scripts
    public static let policy = Logger(subsystem: subsystem, category: "policy")
    /// CPU and memory samples of running jobs
    public static let usage = Logger(subsystem: subsystem, category: "usage")
    /// The menu bar app
    public static let menu = Logger(subsystem: subsystem, category: "menu")
    /// Every message the xq command shows to the person running it
    public static let cli = Logger(subsystem: subsystem, category: "cli")
    /// The MCP server (xq mcp): connections and every tool call
    public static let mcp = Logger(subsystem: subsystem, category: "mcp")
    /// What a status asked the Mac (the CPU sample, ps, simctl, a policy script, the lock of the state): how long
    /// each took, and each that gave no answer within its time limit
    public static let probes = Logger(subsystem: subsystem, category: "probes")

    public static let categories = ["queue", "tidy", "sims", "policy", "usage", "menu", "cli", "mcp", "probes"]

    /// The predicate that selects xq's entries (and one category, if given)
    public static func predicate(category: String? = nil) -> String {
        var p = "subsystem == \"\(subsystem)\""
        if let category { p += " AND category == \"\(category)\"" }
        return p
    }

    /// Whether a --last value is one /usr/bin/log accepts: a number with s, m, h or d, or "boot"
    public static func validLast(_ s: String) -> Bool {
        s == "boot" || s.range(of: "^[0-9]+[smhd]?$", options: .regularExpression) != nil
    }

    /// Arguments for /usr/bin/log: `show` for recent entries, or `stream` to follow new ones
    public static func viewerArguments(follow: Bool, last: String = "1h", category: String? = nil) -> [String] {
        if follow {
            return ["stream", "--predicate", predicate(category: category), "--level", "debug", "--style", "compact"]
        }
        return ["show", "--predicate", predicate(category: category), "--last", last, "--info", "--debug", "--style", "compact"]
    }
}
