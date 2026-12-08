import Foundation

/// One Xcode to use
public struct Xcode: Codable, Equatable, Sendable {
    /// e.g. /Applications/Xcode.app
    public var app: String
    /// e.g. 27.0
    public var version: String
    /// e.g. 27A123
    public var build: String
    /// How it was chosen (--xcode, XQ_XCODE, DEVELOPER_DIR, xcode-select, search)
    public var source: String

    public var developerDir: String { app + "/Contents/Developer" }
    public var name: String { (app as NSString).lastPathComponent }
    /// Xcode 27.0 (Xcode-beta.app)
    public var short: String { "Xcode \(version)" + (name == "Xcode.app" ? "" : " (\(name))") }
}

public enum Xcodes {
    public static let installHint = """
    Xcode not found. Install Xcode from the App Store or developer.apple.com.
    If it is installed, point to it with xcode-select -s <Xcode.app> or xq run --xcode <path to Xcode.app, or version>.
    """

    /// The .app path from a path (/Applications/Xcode.app/Contents/Developer → /Applications/Xcode.app), or nil if not an Xcode
    static func appPath(from path: String) -> String? {
        var p = (path as NSString).standardizingPath
        if let r = p.range(of: ".app/", options: .backwards) { p = String(p[..<r.lowerBound]) + ".app" }
        guard p.hasSuffix(".app") else { return nil }
        return p
    }

    /// Reads an .app (only if it contains xcodebuild)
    public static func info(app: String, source: String) -> Xcode? {
        guard let app = appPath(from: app),
              FileManager.default.isExecutableFile(atPath: app + "/Contents/Developer/usr/bin/xcodebuild") else { return nil }
        let plist = NSDictionary(contentsOfFile: app + "/Contents/version.plist")
            ?? NSDictionary(contentsOfFile: app + "/Contents/Info.plist")
        let version = plist?["CFBundleShortVersionString"] as? String ?? "?"
        let build = plist?["ProductBuildVersion"] as? String ?? ""
        return Xcode(app: app, version: version, build: build, source: source)
    }

    /// All installed Xcodes (newest first)
    public static func installed() async -> [Xcode] {
        var paths: [String] = []
        if let out = await Shell.run("/usr/bin/mdfind", ["kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'"]) {
            paths += out.split(separator: "\n").map(String.init)
        }
        if let apps = try? FileManager.default.contentsOfDirectory(atPath: "/Applications") {
            paths += apps.filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }.map { "/Applications/" + $0 }
        }
        var seen = Set<String>()
        let list = paths.compactMap { p -> Xcode? in
            guard let x = info(app: p, source: "search"), seen.insert(x.app).inserted else { return nil }
            return x
        }
        return list.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
    }

    /// Chooses the Xcode to use.
    /// 1. explicit (xq run --xcode) 2. XQ_XCODE 3. DEVELOPER_DIR 4. xcode-select -p 5. the newest installed one.
    /// explicit and XQ_XCODE are an .app path or a version ("26.2" → an installed 26.2, such as 26.2.1). Throws if given but not found
    public static func resolve(explicit: String? = nil, env: [String: String] = ProcessInfo.processInfo.environment,
                               selected: () async -> String? = { await Shell.run("/usr/bin/xcode-select", ["-p"]) }) async throws -> Xcode {
        for (value, source) in [(explicit, "--xcode"), (env["XQ_XCODE"], "XQ_XCODE")] {
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { continue }
            if v.contains("/") {
                guard let x = info(app: v, source: source) else { throw XQError.xcode("no Xcode at \(source) path: \(v)\n" + installHint) }
                return x
            }
            // Choose by version
            let all = await installed()
            let hits = all.filter { $0.version == v || $0.version.hasPrefix(v + ".") }
            guard var x = hits.first else {
                let have = all.map(\.short).joined(separator: ", ")
                throw XQError.xcode("Xcode \(v) from \(source) is not installed (installed: \(have.isEmpty ? "none" : have))\n" + installHint)
            }
            x.source = source
            return x
        }
        if let d = env["DEVELOPER_DIR"], !d.isEmpty, let x = info(app: d, source: "DEVELOPER_DIR") { return x }
        // If xcode-select points at CommandLineTools, search for Xcode
        if let p = await selected()?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty, let x = info(app: p, source: "xcode-select") {
            return x
        }
        if let x = await installed().first { return x }
        throw XQError.xcode(installHint)
    }

    /// Environment for running simctl etc. (with the chosen Xcode)
    public static func environment(for x: Xcode?) -> [String: String]? {
        guard let x else { return nil }
        var e = ProcessInfo.processInfo.environment
        e["DEVELOPER_DIR"] = x.developerDir
        return e
    }
}
