import Darwin

/// How a job that ended by a signal is told: stopped from outside, or crashed
public enum Signals {
    /// The names of the signals, as `kill -l` says them (macOS numbers)
    static let names: [Int32: String] = [
        SIGHUP: "HUP", SIGINT: "INT", SIGQUIT: "QUIT", SIGILL: "ILL", SIGTRAP: "TRAP", SIGABRT: "ABRT", SIGEMT: "EMT",
        SIGFPE: "FPE", SIGKILL: "KILL", SIGBUS: "BUS", SIGSEGV: "SEGV", SIGSYS: "SYS", SIGPIPE: "PIPE", SIGALRM: "ALRM",
        SIGTERM: "TERM", SIGURG: "URG", SIGSTOP: "STOP", SIGTSTP: "TSTP", SIGCONT: "CONT", SIGCHLD: "CHLD",
        SIGTTIN: "TTIN", SIGTTOU: "TTOU", SIGIO: "IO", SIGXCPU: "XCPU", SIGXFSZ: "XFSZ", SIGVTALRM: "VTALRM",
        SIGPROF: "PROF", SIGWINCH: "WINCH", SIGINFO: "INFO", SIGUSR1: "USR1", SIGUSR2: "USR2",
    ]

    /// "TERM" for 15; nil for a number that is not a signal
    public static func name(_ sig: Int32) -> String? { names[sig] }

    /// Signals a program dies by when it crashes. A job ended by one of these failed
    static let crashes: Set<Int32> = [SIGILL, SIGTRAP, SIGABRT, SIGEMT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS]

    /// Signals that are sent to stop a program: Ctrl-C, a closed terminal, kill, a timeout's SIGTERM or SIGKILL.
    /// A shell whose command was stopped by one of these exits with 128 + its number, so those exit statuses are read
    /// as these signals too. Other statuses above 128 are left as exit codes (a crash under a shell stays a failure)
    static let stops: Set<Int32> = [SIGHUP, SIGINT, SIGQUIT, SIGKILL, SIGTERM]

    /// The signal a job ended by: the one reported for its command, or one of `stops` read from a shell's exit status
    /// 128 + N. nil when it ended on its own (or did not run)
    public static func ended(status: Int32?, signal: Int32?) -> Int32? {
        if let signal { return signal }
        guard let s = status, s > 128, stops.contains(s - 128) else { return nil }
        return s - 128
    }

    /// Whether a job that ended by this signal was stopped from outside rather than failed
    public static func isStop(_ sig: Int32) -> Bool { !crashes.contains(sig) }
}
