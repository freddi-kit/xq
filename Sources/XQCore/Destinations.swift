import Foundation

/// The simulators an xcodebuild command line names with -destination, so that xq run borrows them without --sim
public enum Destinations {
    public struct Found: Equatable, Sendable {
        /// Simulators named by id= or name=, in the order given
        public var sims: [Sim] = []
        /// Why xq cannot tell whether the job uses a simulator (nil: it can). Then a simulator it uses is not borrowed
        public var unsure: String?
    }

    /// The values of -destination (xcodebuild only; xcrun and env may come first)
    public static func specs(_ argv: [String]) -> [String] {
        guard let x = argv.firstIndex(where: XcodeAction.isXcodebuild) else { return [] }
        var out: [String] = []
        var i = x + 1
        while i < argv.count {
            if argv[i] == "-destination", i + 1 < argv.count {
                out.append(argv[i + 1])
                i += 2
                continue
            }
            if argv[i].hasPrefix("-destination=") { out.append(String(argv[i].dropFirst("-destination=".count))) }
            i += 1
        }
        return out
    }

    /// "platform=iOS Simulator,name=iPhone 17e,OS=27.0" as lowercased keys and their values
    static func fields(_ spec: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in spec.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            out[kv[0].lowercased()] = kv.count > 1 ? kv[1] : ""
        }
        return out
    }

    /// Which simulators the command uses. Only xcodebuild is read: any other command (a script, fastlane) is unsure
    public static func find(_ argv: [String], in sims: [Sim]) -> Found {
        guard let x = argv.firstIndex(where: XcodeAction.isXcodebuild) else {
            let program = argv.first.map { ($0 as NSString).lastPathComponent } ?? ""
            return Found(unsure: "\(program) is not xcodebuild")
        }
        let specs = specs(argv)
        if specs.isEmpty {
            let tests = argv[(x + 1)...].contains(where: XcodeAction.testing.contains)
            return Found(unsure: tests ? "xcodebuild runs tests without -destination" : nil)
        }
        var found = Found()
        for spec in specs {
            let f = fields(spec)
            let platform = f["platform"] ?? ""
            if f["generic"] != nil || platform.lowercased().hasPrefix("generic/") { continue }
            let simulator = platform.localizedCaseInsensitiveContains("Simulator")
            if let id = f["id"], !id.isEmpty {
                if let s = sims.first(where: { $0.udid.caseInsensitiveCompare(id) == .orderedSame }) {
                    if !found.sims.contains(s) { found.sims.append(s) }
                } else if simulator {
                    found.unsure = found.unsure ?? "no simulator of this Mac has the id in -destination \(spec)"
                }
                // otherwise a device or a Mac
                continue
            }
            if platform.isEmpty {
                // xcodebuild takes name= without platform= too. The name may also be a device or a Mac: then borrow none
                if let name = f["name"], let s = named(name, os: f["os"], platform: "", in: sims), !found.sims.contains(s) {
                    found.sims.append(s)
                }
                continue
            }
            guard simulator else { continue }
            guard let name = f["name"], !name.isEmpty else {
                found.unsure = found.unsure ?? "-destination \(spec) names no simulator (give name= or id=)"
                continue
            }
            if let s = named(name, os: f["os"], platform: platform, in: sims) {
                if !found.sims.contains(s) { found.sims.append(s) }
            } else {
                found.unsure = found.unsure ?? "no simulator of this Mac matches -destination \(spec)"
            }
        }
        return found
    }

    /// The simulator xcodebuild picks for name= (and OS=): of that platform, the newest OS unless OS names one
    static func named(_ name: String, os: String?, platform: String, in sims: [Sim]) -> Sim? {
        let family = platform.components(separatedBy: " ").first ?? ""
        let runtimeFamily = family.lowercased() == "visionos" ? "xrOS" : family
        var match = sims.filter { $0.name == name }
        if !runtimeFamily.isEmpty { match = match.filter { $0.runtime.contains(".\(runtimeFamily)-") } }
        if let os, !os.isEmpty, os.lowercased() != "latest" {
            match = match.filter { s in
                let version = s.os.split(separator: " ").last.map(String.init) ?? ""
                return version == os || version.hasPrefix(os + ".") || os.hasPrefix(version + ".")
            }
        }
        return match.max { $0.runtime.compare($1.runtime, options: .numeric) == .orderedAscending }
    }
}
