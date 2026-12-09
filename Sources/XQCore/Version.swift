import Foundation

/// The version of xq (xq --version, the MCP server and the release tag)
public enum XQVersion {
    public static let current = "0.2.0"
}

/// Notices when the xq executable a long-running process started from is replaced, for example by install.sh.
/// `xq mcp` runs for a whole agent session, so after an update it would otherwise keep answering with the old rules
public final class InstalledCheck: @unchecked Sendable {
    /// What identifies the file: install.sh moves a new file in place, which changes the inode
    struct Identity: Equatable {
        var inode: UInt64
        var size: UInt64
        var modified: Date
    }

    /// The running executable
    public let path: String
    /// Our version
    public let version: String
    /// When this process started
    public let started: Date
    let identity: Identity?
    /// Reads the version of the installed file (xq --version)
    let probe: @Sendable (String) async -> String?

    private let lock = NSLock()
    private var seen: (Identity, String?)?

    init(path: String, version: String, started: Date = Date(),
         probe: @escaping @Sendable (String) async -> String? = InstalledCheck.versionOf) {
        self.path = path
        self.version = version
        self.started = started
        self.probe = probe
        identity = Self.identity(of: path)
    }

    /// The running xq (call it when the process starts, so that it remembers the file as it was then)
    public static let running = InstalledCheck(
        path: (Bundle.main.executableURL?.resolvingSymlinksInPath().path) ?? CommandLine.arguments[0],
        version: XQVersion.current)

    static func identity(of path: String) -> Identity? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path),
              let inode = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (a[.size] as? NSNumber)?.uint64Value,
              let modified = a[.modificationDate] as? Date else { return nil }
        return Identity(inode: inode, size: size, modified: modified)
    }

    @Sendable static func versionOf(_ path: String) async -> String? {
        await Shell.run(path, ["--version"])?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The installed version when the file was replaced since this process started (or "a newer build" when it
    /// cannot be read), nil while it is the same file
    public func replacedBy() async -> String? {
        guard let identity, let now = Self.identity(of: path), now != identity else { return nil }
        let cached: String?? = lock.withLock { seen.flatMap { $0.0 == now ? .some($0.1) : nil } }
        if let cached { return cached ?? "a newer build" }
        let v = await probe(path)
        lock.withLock { seen = (now, v) }
        return v ?? "a newer build"
    }

    /// A note for every answer of a process whose executable was replaced, nil while it is current
    public func note() async -> String? {
        guard let installed = await replacedBy() else { return nil }
        let at = Self.identity(of: path)?.modified.formatted(date: .omitted, time: .shortened) ?? "?"
        return """
            Note: this xq MCP server is version \(version), started \(started.formatted(date: .omitted, time: .shortened)), \
            but xq was reinstalled at \(at) (now \(installed)). Its answers may follow old rules. Restart the MCP server \
            (in Claude Code: /mcp, or start a new session).
            """
    }
}
