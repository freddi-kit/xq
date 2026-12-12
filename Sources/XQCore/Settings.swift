import Foundation

/// Where settings and policy scripts come from. State (the queue, leases, history) stays in Store.directory.
///
/// - project: the nearest `.xq` folder above the current folder. Commit it with the project.
///   Its config.json changes only the keys it lists, and its policies/ come first.
/// - user: `~/.xq` (or XQ_HOME, which then holds everything). config.json, configs/, active-config, policies/.
/// - bundled: the policies that ship with xq (share/xq/policies next to the bin folder; policies/ in a checkout).
public struct Settings: Sendable {
    public var project: URL?
    public var user: URL
    public var bundled: URL?

    public init(project: URL?, user: URL, bundled: URL?) {
        self.project = project
        self.user = user
        self.bundled = bundled
    }

    /// The settings seen from the current folder
    public static var current: Settings {
        Settings(project: projectDirectory(), user: userDirectory, bundled: bundledPoliciesDirectory)
    }

    /// Your own settings: ~/.xq, or XQ_HOME when set (for trying things in isolation)
    public static var userDirectory: URL {
        if let home = Store.home { return home }
        if let h = ProcessInfo.processInfo.environment["XQ_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return homeSettingsDirectory
    }

    /// ~/.xq
    static var homeSettingsDirectory: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xq") }

    /// The nearest `.xq` folder at or above `start`, other than the user folder. None when `start` is not an
    /// absolute path: the current folder of a process whose folder was deleted reads as "", and climbing a relative
    /// path ("..", "../..") never ends
    public static func projectDirectory(from start: String = FileManager.default.currentDirectoryPath) -> URL? {
        guard start.hasPrefix("/") else { return nil }
        // Neither the user folder in use nor the real ~/.xq is ever a project (XQ_HOME may point elsewhere)
        let skip: Set<String> = [userDirectory.standardizedFileURL.path, homeSettingsDirectory.standardizedFileURL.path]
        var dir = URL(fileURLWithPath: start).standardizedFileURL
        while true {
            let candidate = dir.appendingPathComponent(".xq")
            var isDir: ObjCBool = false
            if !skip.contains(candidate.path), FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
            let parent = dir.deletingLastPathComponent()
            // Each step must get shorter: it stops at "/", whatever the path looks like
            if parent.path.count >= dir.path.count { return nil }
            dir = parent
        }
    }

    /// Where a new project's `.xq` goes: the top of the git repository, or the current folder
    public static func newProjectDirectory() async -> URL {
        let top = await Shell.run("/usr/bin/git", ["rev-parse", "--show-toplevel"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = (top?.isEmpty == false) ? top! : FileManager.default.currentDirectoryPath
        return URL(fileURLWithPath: root).appendingPathComponent(".xq")
    }

    /// The policies that ship with xq: <prefix>/share/xq/policies for <prefix>/bin/xq, or policies/ of the package
    /// when running from a checkout (under .build/)
    public static var bundledPoliciesDirectory: URL? {
        let fm = FileManager.default
        guard let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let bin = exe.deletingLastPathComponent()
        let share = bin.deletingLastPathComponent().appendingPathComponent("share/xq/policies")
        if fm.fileExists(atPath: share.path) { return share }
        var dir = bin
        for _ in 0..<8 {
            if fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
                let p = dir.appendingPathComponent("policies")
                return fm.fileExists(atPath: p.path) ? p : nil
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    // MARK: Policies

    /// Folders searched for a policy by name, first match wins
    public var policyFolders: [(url: URL, kind: String)] {
        var out: [(URL, String)] = []
        if let project { out.append((project.appendingPathComponent("policies"), "project")) }
        out.append((user.appendingPathComponent("policies"), "user"))
        if let bundled { out.append((bundled, "bundled")) }
        return out
    }

    /// The script for a policy name or path.
    /// An absolute path (or ~) is used as is. A relative path is looked up in the project folder, then the user folder.
    /// A name is policies/<name>.js in the project, then the user folder, then the bundled policies
    public func policyURL(named n: String) -> URL {
        let fm = FileManager.default
        let path = (n as NSString).expandingTildeInPath
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        if path.contains("/") || path.hasSuffix(".js") {
            let bases = [project, user].compactMap { $0 }
            return bases.map { $0.appendingPathComponent(path) }.first { fm.fileExists(atPath: $0.path) }
                ?? user.appendingPathComponent(path)
        }
        for f in policyFolders {
            let u = f.url.appendingPathComponent(n + ".js")
            if fm.fileExists(atPath: u.path) { return u }
        }
        return user.appendingPathComponent("policies/\(n).js")
    }

    /// Every script that can be chosen by name, with where it comes from (a project script hides a user or bundled one)
    public func policyScripts() -> [(name: String, url: URL, kind: String)] {
        var seen = Set<String>()
        var out: [(String, URL, String)] = []
        for f in policyFolders {
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: f.url.path)) ?? []).filter { $0.hasSuffix(".js") }.sorted()
            for file in files {
                let name = String(file.dropLast(3))
                guard seen.insert(name).inserted else { continue }
                out.append((name, f.url.appendingPathComponent(file), f.kind))
            }
        }
        return out
    }

    // MARK: Config

    /// The project's config.json (it may not exist)
    public var projectConfigURL: URL? { project?.appendingPathComponent("config.json") }

    /// Keys whose value is an object that a project changes key by key instead of replacing it
    public static let mergedKeyByKey: Set<String> = ["policyOptions"]

    /// The config as JSON: the user's config file in use, with the project's keys laid over it.
    /// policyOptions is merged key by key
    public func mergedConfig(userConfig: URL) -> [String: Any] {
        var o = Self.readJSON(userConfig)
        if let p = projectConfigURL {
            let project = Self.readJSON(p)
            for (k, v) in project {
                if Self.mergedKeyByKey.contains(k), let a = o[k] as? [String: Any], let b = v as? [String: Any] {
                    o[k] = a.merging(b) { _, new in new }
                } else {
                    o[k] = v
                }
            }
        }
        return o
    }

    public static func readJSON(_ url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return o
    }
}
