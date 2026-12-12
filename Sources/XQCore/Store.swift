import Foundation
import os

/// State in ~/Library/Application Support/xq/ (state.json is protected by flock on state.lock).
/// Settings live elsewhere (see Settings): ~/.xq for your own, .xq in a project
public enum Store {
    /// One folder for the state and the settings within a task, like XQ_HOME. The tests use it, because setting
    /// XQ_HOME would change every test running in the same process
    @TaskLocal public static var home: URL?

    /// The state folder. XQ_HOME can point somewhere else (it then holds the settings too)
    public static var directory: URL {
        if let home { return home }
        if let h = ProcessInfo.processInfo.environment["XQ_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("xq")
    }

    static var stateURL: URL { directory.appendingPathComponent("state.json") }
    static var lockURL: URL { directory.appendingPathComponent("state.lock") }
    /// When simulators became unused (State.simIdleSince)
    static var idleURL: URL { directory.appendingPathComponent("idle.json") }
    /// When simulators were last given back (State.simReturned)
    static var returnedURL: URL { directory.appendingPathComponent("returned.json") }
    /// The config file in use (see activeConfig)
    public static var configURL: URL { configURL(named: activeConfig.name) }
    /// More config files: configs/<name>.json in the user folder
    public static var configsDirectory: URL { Settings.userDirectory.appendingPathComponent("configs") }
    /// The config chosen with xq config use or the menu bar
    static var activeConfigURL: URL { Settings.userDirectory.appendingPathComponent("active-config") }
    /// Your own policy scripts: policies/<name>.js in the user folder
    public static var policiesDirectory: URL { Settings.userDirectory.appendingPathComponent("policies") }

    /// The config in use: XQ_CONFIG (a name or a path) for this process, then the one chosen for everyone, then "default"
    public static var activeConfig: (name: String, source: String) {
        if let e = ProcessInfo.processInfo.environment["XQ_CONFIG"], !e.isEmpty { return (e, "XQ_CONFIG") }
        if let s = try? String(contentsOf: activeConfigURL, encoding: .utf8) {
            let n = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !n.isEmpty, FileManager.default.fileExists(atPath: configURL(named: n).path) { return (n, "chosen with xq config use") }
        }
        return ("default", "default")
    }

    /// "default" is config.json in the user folder; a name is configs/<name>.json; anything with a slash is a path
    public static func configURL(named name: String) -> URL {
        if name == "default" { return Settings.userDirectory.appendingPathComponent("config.json") }
        let path = (name as NSString).expandingTildeInPath
        if path.contains("/") { return URL(fileURLWithPath: path) }
        return configsDirectory.appendingPathComponent(name.hasSuffix(".json") ? name : name + ".json")
    }

    /// "default" and every configs/*.json
    public static func configNames() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: configsDirectory.path)) ?? []
        return ["default"] + files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    /// Use a config for everyone (the menu bar and every xq that has no XQ_CONFIG)
    public static func useConfig(_ name: String) throws {
        guard FileManager.default.fileExists(atPath: configURL(named: name).path) else {
            throw XQError.usage("no config named \(name) (xq config list; make one with xq config new \(name))")
        }
        try ensureUserDirectory()
        try Data((name + "\n").utf8).write(to: activeConfigURL, options: .atomic)
    }

    /// A new config file, copied from the one in use
    public static func newConfig(_ name: String) throws -> URL {
        guard name != "default", name.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
            throw XQError.usage("use letters, digits, - and _ for a config name (not \"default\")")
        }
        let url = configURL(named: name)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw XQError.usage("\(url.path) already exists") }
        try FileManager.default.createDirectory(at: configsDirectory, withIntermediateDirectories: true)
        let data = try (try? Data(contentsOf: configURL)) ?? encoder.encode(Config())
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Set one key of the config in use (or of the project's .xq/config.json), keeping every other key
    /// (also ones xq does not know, such as policyOptions)
    public static func setConfigValue(_ key: String, _ value: Any?, in file: URL? = nil) throws {
        let url = file ?? configURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var o = try readConfigObject(url)
        o[key] = value
        let data = try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    /// The keys of a config file, for changing one of them: none when it does not exist (or holds only spaces). One
    /// that exists and is not a JSON object (a comma missing while it is edited by hand) is an error: writing the
    /// one key over it would drop every other
    static func readConfigObject(_ url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        if String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw XQError.usage("\(url.path) is not valid JSON: fix it first (nothing was changed)")
        }
        return object
    }

    static func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static func ensureUserDirectory() throws {
        try FileManager.default.createDirectory(at: Settings.userDirectory, withIntermediateDirectories: true)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Takes the lock, reads the state, lets body modify it, and writes it back
    public static func update<T>(_ body: (inout State) throws -> T) throws -> T {
        try ensureDirectory()
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw XQError.io("cannot open lock file: \(lockURL.path)") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw XQError.io("cannot take the lock") }
        defer { flock(fd, LOCK_UN) }
        return try change(body)
    }

    /// The same, but gives up (nil, and nothing is changed) when the lock cannot be taken within limit: for display,
    /// which must not wait for whoever holds the lock on a Mac too busy to let it go. A nil limit waits like update
    public static func update<T>(within limit: Duration?, _ body: (inout State) throws -> T) async throws -> T? {
        guard let limit else { return try update(body) }
        try ensureDirectory()
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw XQError.io("cannot open lock file: \(lockURL.path)") }
        defer { close(fd) }
        let deadline = ContinuousClock.now + limit
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw XQError.io("cannot take the lock") }
            if ContinuousClock.now >= deadline || Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(20))
        }
        defer { flock(fd, LOCK_UN) }
        return try change(body)
    }

    /// Reads the state, lets body modify it, and writes it back. The caller holds the lock
    private static func change<T>(_ body: (inout State) throws -> T) throws -> T {
        var state = try loadState()
        let before = state
        let result = try body(&state)
        // Whatever path gave a simulator back (give, a lease running out, a running job ending, tidy), note when.
        // A waiting job that leaves the queue was never lent its simulators, so it gives nothing back
        let now = Date()
        for udid in before.lentSims.subtracting(state.lentSims) { state.simReturned[udid] = now }
        if state != before {
            let data = try encoder.encode(state)
            try data.write(to: stateURL, options: .atomic)
        }
        if state.simIdleSince != before.simIdleSince {
            try encoder.encode(state.simIdleSince).write(to: idleURL, options: .atomic)
        }
        if state.simReturned != before.simReturned {
            try encoder.encode(state.simReturned).write(to: returnedURL, options: .atomic)
        }
        return result
    }

    /// Read only (no lock; writes are atomic, so a half-written file is never read). A state file that cannot be
    /// read shows as an empty state (loadState says why)
    public static func readState() -> State {
        do {
            return try loadState()
        } catch {
            Log.queue.error("\(String(describing: error), privacy: .public)")
            return State()
        }
    }

    /// The state, for a change: no file is an empty state, but a file that exists and cannot be read (written by a
    /// newer xq with a value this one does not know, or damaged) is an error. Writing an empty state over it would
    /// lose the queue, the loans, the history and the job numbers, so it is left as it is
    static func loadState() throws -> State {
        var s = State()
        if FileManager.default.fileExists(atPath: stateURL.path) {
            do {
                s = try decoder.decode(State.self, from: try Data(contentsOf: stateURL))
            } catch {
                throw XQError.io("""
                    cannot read \(stateURL.path), so nothing was changed (\(Self.reason(error))). If a newer xq wrote it, \
                    use that one (and restart the menu bar app and xq mcp); to start over with an empty queue, move the file away
                    """)
            }
        }
        if let data = try? Data(contentsOf: idleURL), let idle = try? decoder.decode([String: Date].self, from: data) {
            s.simIdleSince = idle
        }
        if let data = try? Data(contentsOf: returnedURL), let returned = try? decoder.decode([String: Date].self, from: data) {
            s.simReturned = returned
        }
        return s
    }

    /// Where a file could not be decoded, in a few words
    static func reason(_ error: Error) -> String {
        switch error {
        case DecodingError.dataCorrupted(let c), DecodingError.keyNotFound(_, let c), DecodingError.typeMismatch(_, let c),
             DecodingError.valueNotFound(_, let c):
            let path = c.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            return path.isEmpty ? c.debugDescription : "\(path): \(c.debugDescription)"
        default:
            return error.localizedDescription
        }
    }

    /// The config in use as JSON: the user's config file, with the project's .xq/config.json laid over it
    public static func rawConfig() -> [String: Any] {
        Settings.current.mergedConfig(userConfig: configURL)
    }

    /// The config in use (user file + project keys), with XQ_POLICY (if set) as its policy
    public static func config() -> Config {
        let raw = rawConfig()
        var c = (try? JSONSerialization.data(withJSONObject: raw)).flatMap { try? decoder.decode(Config.self, from: $0) } ?? Config()
        if let p = ProcessInfo.processInfo.environment["XQ_POLICY"], !p.isEmpty { c.policy = p }
        return c
    }

    /// Writes the default settings if none exist
    public static func writeDefaultConfigIfMissing() throws {
        try ensureUserDirectory()
        let url = configURL(named: "default")
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try encoder.encode(Config()).write(to: url, options: .atomic)
    }
}

public enum XQError: Error, CustomStringConvertible {
    case io(String)
    case usage(String)
    case sim(String)
    case xcode(String)

    public var description: String {
        switch self {
        case .io(let s), .usage(let s), .sim(let s), .xcode(let s): s
        }
    }
}
