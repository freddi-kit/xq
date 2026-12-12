import Foundation
import Testing
@testable import XQCore

/// Policies: the built-in ones, and scripts found by name in a project's .xq/policies, the user's policies or the
/// bundled ones, or by path. Their answers, their failures and the ctx they get
@Suite struct PolicyScriptTests {
    /// A scratch folder with three places for policies: a project (.xq), a user folder and bundled policies
    struct Places {
        let root: URL
        var project: URL { root.appendingPathComponent("MyApp/.xq") }
        var user: URL { root.appendingPathComponent("user") }
        var bundled: URL { root.appendingPathComponent("bundled") }
        var settings: Settings { Settings(project: project, user: user, bundled: bundled) }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("xq-policy-\(UUID().uuidString)")
            let fm = FileManager.default
            for dir in [project.appendingPathComponent("policies"), user.appendingPathComponent("policies"), bundled] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try Data(#"{"watch": ["no-such-process"]}"#.utf8).write(to: user.appendingPathComponent("config.json"))
        }

        func write(_ text: String, to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    static let roomy = Resources(cores: 10, load1: 2, availableGB: 30, totalGB: 64, thermal: 0)

    @Test func builtinPolicies() {
        var c = Config()
        #expect(Policy.name(c) == "cores" && Policy.url(c) == nil && !Policy.isCustom(c) && Policy.label(c) == nil)
        c.policy = ""
        #expect(Policy.name(c) == "cores")
        for name in ["cores", "sims", "agent"] {
            c.policy = name
            #expect(Policy.name(c) == name && Policy.url(c) == nil && Policy.label(c) == nil, "\(name)")
            #expect(Policy.byAgent(c) == (name == "agent"))
        }
        #expect(Policy.builtins.map(\.name) == ["cores", "sims", "agent"])
        #expect(Policy.agent == "agent")
    }

    /// A name is policies/<name>.js in the project, then the user folder, then the bundled policies; a missing one
    /// is where the user would put it
    @Test func findsAScriptByName() throws {
        let p = try Places()
        defer { p.remove() }
        let s = p.settings
        #expect(s.policyURL(named: "gate") == p.user.appendingPathComponent("policies/gate.js"), "nowhere yet: the user's folder")

        try p.write("function decide(ctx) {}", to: p.bundled.appendingPathComponent("gate.js"))
        #expect(s.policyURL(named: "gate") == p.bundled.appendingPathComponent("gate.js"))
        try p.write("function decide(ctx) {}", to: p.user.appendingPathComponent("policies/gate.js"))
        #expect(s.policyURL(named: "gate") == p.user.appendingPathComponent("policies/gate.js"))
        try p.write("function decide(ctx) {}", to: p.project.appendingPathComponent("policies/gate.js"))
        #expect(s.policyURL(named: "gate") == p.project.appendingPathComponent("policies/gate.js"))

        #expect(Policy.url(named: "gate", settings: s) == p.project.appendingPathComponent("policies/gate.js"))
        #expect(Policy.url(named: "agent", settings: s) == nil, "a built-in name is never a script")

        // Without a project or bundled policies, only the user's folder is searched
        let userOnly = Settings(project: nil, user: p.user, bundled: nil)
        #expect(userOnly.policyFolders.map(\.kind) == ["user"])
        #expect(s.policyFolders.map(\.kind) == ["project", "user", "bundled"])
        #expect(userOnly.policyURL(named: "gate") == p.user.appendingPathComponent("policies/gate.js"))
        #expect(userOnly.projectConfigURL == nil)
        #expect(s.projectConfigURL == p.project.appendingPathComponent("config.json"))
    }

    /// A path: absolute (or ~) as it is; relative in the project folder, then the user folder
    @Test func findsAScriptByPath() throws {
        let p = try Places()
        defer { p.remove() }
        let s = p.settings
        #expect(s.policyURL(named: "/Users/u/rules/gate.js") == URL(fileURLWithPath: "/Users/u/rules/gate.js"))
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(s.policyURL(named: "~/rules/gate.js").path == (home as NSString).appendingPathComponent("rules/gate.js"))

        #expect(s.policyURL(named: "rules/gate.js") == p.user.appendingPathComponent("rules/gate.js"), "missing: the user folder")
        #expect(s.policyURL(named: "night.js") == p.user.appendingPathComponent("night.js"))
        try p.write("", to: p.user.appendingPathComponent("rules/gate.js"))
        #expect(s.policyURL(named: "rules/gate.js") == p.user.appendingPathComponent("rules/gate.js"))
        try p.write("", to: p.project.appendingPathComponent("rules/gate.js"))
        #expect(s.policyURL(named: "rules/gate.js") == p.project.appendingPathComponent("rules/gate.js"))
        try p.write("", to: p.project.appendingPathComponent("night.js"))
        #expect(s.policyURL(named: "night.js") == p.project.appendingPathComponent("night.js"))
        #expect(Settings(project: nil, user: p.user, bundled: nil).policyURL(named: "rules/gate.js")
            == p.user.appendingPathComponent("rules/gate.js"))
    }

    /// Every script that can be chosen: built-in ones first, then each name once (a project hides the user's and the
    /// bundled one), with the first comment line as its summary
    @Test func listsTheChoices() throws {
        let p = try Places()
        defer { p.remove() }
        try p.write("// gate — waits at night\nfunction decide(ctx) {}", to: p.project.appendingPathComponent("policies/gate.js"))
        try p.write("// the user's gate\nfunction decide(ctx) {}", to: p.user.appendingPathComponent("policies/gate.js"))
        try p.write("// solo: keeps one at a time\n", to: p.user.appendingPathComponent("policies/solo.js"))
        try p.write("// Keeps two at most\n", to: p.user.appendingPathComponent("policies/pair.js"))
        try p.write("function decide(ctx) { return true }", to: p.bundled.appendingPathComponent("eager.js"))
        try p.write("", to: p.bundled.appendingPathComponent("empty.js"))
        try p.write("not a policy", to: p.bundled.appendingPathComponent("README.md"))

        let scripts = p.settings.policyScripts()
        #expect(scripts.map(\.name) == ["gate", "pair", "solo", "eager", "empty"])
        #expect(scripts.map(\.kind) == ["project", "user", "user", "bundled", "bundled"])
        #expect(scripts[0].url == p.project.appendingPathComponent("policies/gate.js"))

        let choices = Policy.choices(settings: p.settings)
        #expect(choices.map(\.name) == ["cores", "sims", "agent", "gate", "pair", "solo", "eager", "empty"])
        #expect(choices.prefix(3).allSatisfy { $0.kind == "built-in" && !$0.summary.isEmpty })
        #expect(choices.map(\.summary).suffix(5) == ["waits at night", "Keeps two at most", "keeps one at a time", "", ""])
        #expect(choices[3] == Policy.Choice(name: "gate", kind: "project", summary: "waits at night"))
    }

    /// A name typed on the command line: a relative .js that exists from here becomes an absolute path
    @Test func normalizesWhatIsTyped() throws {
        let p = try Places()
        defer { p.remove() }
        #expect(Policy.normalize("gate") == "gate")
        #expect(Policy.normalize("/Users/u/gate.js") == "/Users/u/gate.js")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(Policy.normalize("~/gate.js") == (home as NSString).appendingPathComponent("gate.js"))
        #expect(Policy.normalize("no-such-folder-\(UUID().uuidString)/gate.js").hasPrefix("no-such-folder-"), "missing: as typed")

        // The same file, named from the current folder with ../
        let file = p.user.appendingPathComponent("policies/here.js")
        try p.write("function decide(ctx) {}", to: file)
        let cwd = FileManager.default.currentDirectoryPath
        let up = String(repeating: "../", count: URL(fileURLWithPath: cwd).pathComponents.count - 1)
        let relative = up + String(file.path.dropFirst())
        let normalized = Policy.normalize(relative)
        #expect(normalized == cwd + "/" + relative)
        #expect(FileManager.default.fileExists(atPath: normalized))
    }

    /// policy use writes the name to the config in use (cores by removing the key), or to a project's config
    @Test func usesAPolicy() throws {
        let p = try Places()
        defer { p.remove() }
        try Store.$home.withValue(p.user) {
            try Policy.use("agent")
            #expect(Settings.readJSON(Store.configURL)["policy"] as? String == "agent")
            #expect(Settings.readJSON(Store.configURL)["watch"] as? [String] == ["no-such-process"], "other keys stay")
            try Policy.use("cores")
            #expect(Settings.readJSON(Store.configURL)["policy"] == nil, "cores is the default")

            let projectConfig = p.project.appendingPathComponent("config.json")
            try Policy.use("cores", in: projectConfig)
            #expect(Settings.readJSON(projectConfig)["policy"] as? String == "cores", "a project overrides the user's choice")

            #expect(throws: XQError.self) { try Policy.use("no-such-policy-\(UUID().uuidString)") }
            do {
                try Policy.use("night-only")
                Issue.record("a missing script was accepted")
            } catch {
                #expect("\(error)".hasPrefix("no policy named night-only (") && "\(error)".contains("does not exist"))
            }

            let script = p.root.appendingPathComponent("gate.js")
            try p.write("function decide(ctx) {}", to: script)
            try Policy.use(script.path)
            #expect(Settings.readJSON(Store.configURL)["policy"] as? String == script.path)
            try p.write("function decide(ctx) {}", to: p.user.appendingPathComponent("policies/gate.js"))
            try Policy.use("gate")
            #expect(Store.config().policy == "gate")
            #expect(Policy.isCustom(Store.config()) && Policy.label(Store.config()) == "gate.js")
            #expect(Policy.url(Store.config()) == p.user.appendingPathComponent("policies/gate.js"))
        }
    }

    /// decide runs the script of the policy in use; a built-in policy is not asked, and a script that cannot be
    /// read fails (the built-in rule then decides)
    @Test func decideRunsTheScriptInUse() async throws {
        let p = try Places()
        defer { p.remove() }
        try p.write(#"function decide(ctx) { return {allow: ctx.slots > 1, reason: "slots " + ctx.slots} }"#,
                    to: p.user.appendingPathComponent("policies/gate.js"))
        try await Store.$home.withValue(p.user) {
            var c = Config()
            #expect(await Policy.decide(config: c, context: ["slots": 1]) == .builtin)
            c.policy = "gate"
            #expect(await Policy.decide(config: c, context: ["slots": 1]) == .decided(.init(allow: false, reason: "slots 1")))
            #expect(await Policy.decide(config: c, context: ["slots": 2]) == .decided(.init(allow: true, reason: "slots 2")))
            c.policy = p.root.appendingPathComponent("missing.js").path
            #expect(await Policy.decide(config: c, context: [:]) == .failed("cannot read missing.js"))
            #expect(await Policy.decide(config: c, context: [:]) == .failed("cannot read missing.js"), "the same failure again")
            c.policy = "gate"
            #expect(await Policy.decide(config: c, context: ["slots": 3]) == .decided(.init(allow: true, reason: "slots 3")))
        }
    }

    /// Each kind of outcome is logged; a failure only when it changes, and "works again" after one
    @Test func logsOutcomes() {
        let d = Policy.Decision(allow: true, reason: "fine")
        for outcome: Policy.Outcome in [.failed("a"), .failed("a"), .decided(d), .failed("b"), .builtin, .builtin, .decided(d)] {
            Policy.logOutcome(outcome, name: "gate.js", seconds: 0.01)
        }
    }

    /// What a script may return, and how it fails
    @Test func scriptAnswers() {
        func run(_ source: String, _ ctx: [String: Any] = ["slots": 1]) -> Policy.Outcome {
            Policy.run(source: source, name: "gate.js", context: ctx)
        }
        #expect(run("function decide(ctx) { return true }") == .decided(.init(allow: true, reason: "")))
        #expect(run("function decide(ctx) { return false }") == .decided(.init(allow: false, reason: "gate.js decided to wait")))
        #expect(run("function decide(ctx) { return {allow: false} }") == .decided(.init(allow: false, reason: "gate.js decided to wait")))
        #expect(run("function decide(ctx) { return {allow: true, reason: 5} }") == .decided(.init(allow: true, reason: "")))
        #expect(run(#"function decide(ctx) { return {allow: false, reason: "busy"} }"#) == .decided(.init(allow: false, reason: "busy")))
        #expect(run("function decide(ctx) { return undefined }") == .builtin)
        #expect(run("function decide(ctx) { return null }") == .builtin)
        #expect(run(#"function decide(ctx) { return {allow: "yes"} }"#)
            == .failed(#"gate.js: decide must return {allow: true or false, reason: "text"}"#))
        #expect(run("function decide(ctx) { return 3 }")
            == .failed(#"gate.js: decide must return {allow: true or false, reason: "text"}"#))
        #expect(run("var decide = 1") == .failed("gate.js has no decide(ctx)"))
        #expect(run("") == .failed("gate.js has no decide(ctx)"))
        guard case .failed(let syntax) = run("function decide(ctx) {") else { Issue.record("a syntax error ran"); return }
        #expect(syntax.hasPrefix("gate.js: ") && syntax.contains("SyntaxError"), "\(syntax)")
        guard case .failed(let thrown) = run(#"function decide(ctx) { throw new Error("boom") }"#) else {
            Issue.record("a throwing decide did not fail"); return
        }
        #expect(thrown == "gate.js: Error: boom")
        guard case .failed(let missing) = run("function decide(ctx) { return ctx.nothing.here }") else {
            Issue.record("reading a missing key did not fail"); return
        }
        #expect(missing.hasPrefix("gate.js: TypeError"), "\(missing)")
        #expect(run("function decide(ctx) { return true }", ["when": Date()]) == .failed("cannot build ctx"))
    }

    /// The ctx a script gets: the machine, the job (or null), the estimate, running jobs, programs outside xq,
    /// slots, the youngest job, what the built-in rule says, and the raw config
    @Test func contextForAScript() throws {
        let p = try Places()
        defer { p.remove() }
        let now = Date()
        var c = Config()
        c.jobCores = 4
        c.jobGB = 6
        c.reserveGB = 4
        c.rampSeconds = 0
        var s = State()
        var waiting = Job(id: 2, label: "Widgets build", cwd: "/w/Widgets", argv: ["xcodebuild"], wrapperPid: 102, sims: ["S1"])
        waiting.userCores = 2
        waiting.userGB = 3
        s.jobs = [Job(id: 1, label: "MyApp build", cwd: "/w/MyApp", argv: ["xcodebuild"], wrapperPid: 101, sims: []), waiting]
        Scheduler.start(1, in: &s, sims: [], now: now.addingTimeInterval(-100))
        let procs = ProcTable([
            Proc(pid: 101, ppid: 1, args: "xq run", cpu: 50),
            Proc(pid: 102, ppid: 1, args: "xq run"),
            Proc(pid: 900, ppid: 1, args: "/usr/bin/xcodebuild -scheme Sketchbook build", elapsed: 30, cpu: 150),
        ])
        var machine = Self.roomy
        machine.busyCores = 3.5
        try Store.$home.withValue(p.user) {
            let ctx = Policy.context(job: s.jobs[1], state: s, procs: procs, config: c, resources: machine,
                                     builtin: .resources("not enough free CPU"), now: now)
            #expect(JSONSerialization.isValidJSONObject(ctx))
            let job = try #require(ctx["job"] as? [String: Any])
            #expect(job["id"] as? Int == 2 && job["cores"] as? Double == 2 && job["gb"] as? Double == 3 && job["sims"] as? [String] == ["S1"])
            let estimate = try #require(ctx["estimate"] as? [String: Any])
            #expect(estimate["cores"] as? Double == 2 && estimate["gb"] as? Double == 3)
            #expect(estimate["source"] as? String == "cores from xq run, memory from xq run")
            #expect((ctx["machine"] as? [String: Any])?["busyCores"] as? Double == 3.5)
            #expect(ctx["occupied"] as? Int == 2 && ctx["slots"] as? Int == 1)
            #expect(ctx["youngestSeconds"] as? Double == 30, "the program outside xq started last")
            let running = try #require(ctx["running"] as? [[String: Any]])
            #expect(running.count == 1 && running[0]["id"] as? Int == 1 && abs((running[0]["seconds"] as? Double ?? 0) - 100) < 0.001)
            let foreign = try #require(ctx["foreign"] as? [[String: Any]])
            #expect(foreign.count == 1 && foreign[0]["pid"] as? Int == 900 && foreign[0]["name"] as? String == "xcodebuild")
            #expect((ctx["usage"] as? [String: Any])?["buildCores"] as? Double == 2)
            let builtin = try #require(ctx["builtin"] as? [String: Any])
            #expect(builtin["allow"] as? Bool == false && builtin["reason"] as? String == "not enough free CPU")
            #expect(builtin["maxSlots"] as? Int == 2)
            #expect((ctx["config"] as? [String: Any])?["watch"] as? [String] == ["no-such-process"])
            #expect(ctx["reserveGB"] as? Double == 4)

            // The next ordinary job, with nothing running
            let empty = Policy.context(job: nil, state: State(), procs: ProcTable([]), config: Config(), resources: Self.roomy,
                                       builtin: nil, now: now)
            #expect(empty["job"] is NSNull && empty["youngestSeconds"] is NSNull)
            #expect((empty["machine"] as? [String: Any])?["busyCores"] is NSNull)
            #expect((empty["builtin"] as? [String: Any])?["allow"] as? Bool == true)
            #expect(JSONSerialization.isValidJSONObject(empty))
            // A script reads it as JSON
            let r = Policy.run(source: "function decide(ctx) { return {allow: ctx.job === null, reason: ctx.config.watch[0]} }",
                               name: "gate.js", context: empty)
            #expect(r == .decided(.init(allow: true, reason: "no-such-process")))
        }
    }
}

/// Where settings come from: the project's .xq above the current folder, the user's folder, and the merged config
@Suite struct SettingsPlacesTests {
    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xq-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    @Test func findsTheNearestProjectFolder() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let deep = root.appendingPathComponent("MyApp/Sources/Views")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("MyApp/.xq"), withIntermediateDirectories: true)
        // A file named .xq is not a project folder
        try Data().write(to: root.appendingPathComponent("MyApp/Sources/.xq"))

        let found = Settings.projectDirectory(from: deep.path)
        #expect(found?.path == root.appendingPathComponent("MyApp/.xq").path)
        #expect(Settings.projectDirectory(from: root.appendingPathComponent("MyApp").path)?.path == found?.path)
        #expect(Settings.projectDirectory(from: root.path) == nil)
        // A deleted current folder reads as "": no project, and the search ends (it used to climb ".." forever)
        #expect(Settings.projectDirectory(from: "") == nil)
        #expect(Settings.projectDirectory(from: "MyApp/Sources") == nil)
        #expect(Settings.projectDirectory(from: "/") == nil)

        // The user folder in use is never a project, even when it is called .xq
        Store.$home.withValue(root.appendingPathComponent("MyApp/.xq")) {
            #expect(Settings.userDirectory.path == root.appendingPathComponent("MyApp/.xq").path)
            #expect(Settings.projectDirectory(from: deep.path) == nil)
        }
        #expect(Settings.homeSettingsDirectory.lastPathComponent == ".xq")
    }

    /// The project's keys win; policyOptions is merged key by key
    @Test func mergesTheProjectConfig() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let user = root.appendingPathComponent("user.json")
        let project = root.appendingPathComponent("MyApp/.xq")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(#"{"slots": 2, "watch": ["xcodebuild"], "policyOptions": {"a": 1, "b": 2}, "keep": {"x": 1}}"#.utf8).write(to: user)

        let s = Settings(project: project, user: root, bundled: nil)
        // No project config yet: the user's as it is
        #expect(s.mergedConfig(userConfig: user)["slots"] as? Int == 2)

        try Data(#"{"slots": 3, "policy": "sims", "policyOptions": {"b": 5, "c": 6}, "keep": {"y": 2}}"#.utf8)
            .write(to: project.appendingPathComponent("config.json"))
        let merged = s.mergedConfig(userConfig: user)
        #expect(merged["slots"] as? Int == 3 && merged["policy"] as? String == "sims")
        #expect(merged["watch"] as? [String] == ["xcodebuild"])
        #expect(merged["policyOptions"] as? [String: Int] == ["a": 1, "b": 5, "c": 6])
        #expect(merged["keep"] as? [String: Int] == ["y": 2], "other objects are replaced")

        // A policyOptions that is not an object replaces the user's
        try Data(#"{"policyOptions": 7}"#.utf8).write(to: project.appendingPathComponent("config.json"))
        #expect(s.mergedConfig(userConfig: user)["policyOptions"] as? Int == 7)

        // Missing or broken files read as nothing
        #expect(Settings.readJSON(root.appendingPathComponent("none.json")).isEmpty)
        try Data("[1, 2]".utf8).write(to: user)
        #expect(Settings.readJSON(user).isEmpty)
        try Data("{".utf8).write(to: user)
        #expect(s.mergedConfig(userConfig: user)["policyOptions"] as? Int == 7)
    }

    /// A new project's .xq goes at the top of the git repository (the tests run inside one), or the current folder
    @Test func newProjectFolder() async {
        let url = await Settings.newProjectDirectory()
        #expect(url.lastPathComponent == ".xq")
        #expect(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    /// The bundled policies, when found, are a folder that exists
    @Test func bundledPolicies() {
        if let dir = Settings.bundledPoliciesDirectory {
            #expect(FileManager.default.fileExists(atPath: dir.path))
        }
        let current = Settings.current
        // By path: ~/.xq gets a trailing slash once it exists, and other tests may make it in between
        #expect(current.user.standardizedFileURL.path == Settings.userDirectory.standardizedFileURL.path)
    }
}

/// Reading the version of an installed xq
@Suite struct VersionProbeTests {
    @Test func readsTheVersionOfTheBuiltXq() async throws {
        let xq = try #require(MCPStdioTests.xq, "the xq command is built next to the tests")
        #expect(await InstalledCheck.versionOf(xq) == XQVersion.current)
        #expect(await InstalledCheck.versionOf("/no/such/xq") == nil)
    }

    /// A file that cannot be read has no identity, and nothing is reported about it
    @Test func aMissingFileIsNeverReplaced() async {
        let check = InstalledCheck(path: "/no/such/xq", version: "1.0.0") { _ in "2.0.0" }
        #expect(check.identity == nil)
        #expect(await check.replacedBy() == nil)
        #expect(await check.note() == nil)
        #expect(InstalledCheck.installed(for: "/Users/u/bin/xq") == "/Users/u/bin/xq")
        #expect(InstalledCheck.installed(for: "/Users/u/Cellar/xq/") == "/Users/u/Cellar/xq/", "no keg version")
    }

    /// The version the running xq reports, from one place
    @Test func theRunningXqHasTheCurrentVersion() {
        #expect(InstalledCheck.running.version == XQVersion.current)
        #expect(!InstalledCheck.running.path.isEmpty)
    }
}
