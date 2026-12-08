import Foundation

/// What `xq run` received after its own options. The command is captured as is (so that its own options reach it),
/// which means a mistyped xq option or --help would otherwise become the command
public enum RunArguments: Equatable, Sendable {
    /// The command to run
    case command([String])
    /// --help, -h or -help before the command
    case help
    /// An option xq does not know, before the command (a typo such as --lable)
    case unknownOption(String)
    /// Nothing to run
    case missing

    /// The usage shown when the arguments are wrong
    public static let usage = "xq run [options] -- <command>"

    static let helpWords: Set<String> = ["--help", "-h", "-help"]

    /// Reads what xq run captured. After "--" everything is the command, even --help. Without "--" the command starts
    /// at the first word that is not an option (xq run make), and an option there is xq's own: help or a mistake
    public static func parse(_ captured: [String]) -> RunArguments {
        guard let first = captured.first else { return .missing }
        if first == "--" {
            let rest = Array(captured.dropFirst())
            return rest.isEmpty ? .missing : .command(rest)
        }
        if helpWords.contains(first) { return .help }
        if first.hasPrefix("-") { return .unknownOption(first) }
        return .command(captured)
    }
}
