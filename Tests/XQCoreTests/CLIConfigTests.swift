import Foundation
import Testing
@testable import XQCore

/// xq config, xq policy and the argument checks of xq log, run as a person runs them in a scratch home
@Suite(.serialized) struct CLIConfigTests {
    typealias F = QueueFixture

    func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func json(_ url: URL) -> [String: Any] { Settings.readJSON(url) }

    // MARK: config

    @Test func configShowPathAndList() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let config = cli.home.appendingPathComponent("config.json").path
        for args in [["config"], ["config", "show"]] {
            let r = try await cli.run(args)
            #expect(r.status == 0)
            #expect(r.out == "user: default  \(config)  (default)\n" + #"{"watch": ["no-such-process"]}"# + "\n")
        }
        #expect(try await cli.run(["config", "path"]).out == config + "\n")
        #expect(try await cli.run(["config", "list"]).out == "* default  \(config)\n")
    }

    /// A config file that is not there, for the user (XQ_CONFIG names one) and for a project (.xq without config.json)
    @Test func configShowOfMissingFiles() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let app = try F.folder(cli, "MyApp")
        try FileManager.default.createDirectory(at: app.appendingPathComponent(".xq"), withIntermediateDirectories: true)
        let r = try await cli.run(["config"], env: ["XQ_CONFIG": "nope"], cwd: app)
        #expect(r.status == 0)
        #expect(r.out.hasPrefix("user: nope  \(cli.home.path)/configs/nope.json  (XQ_CONFIG)\n(missing)\n"
                                + "project: \(app.path)/.xq/config.json\n(missing)\nin use here:\n"))
    }

    @Test func configNewAndUse() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let fast = cli.home.appendingPathComponent("configs/fast.json")

        for name in ["default", "my config"] {
            let bad = try await cli.run(["config", "new", name])
            #expect(bad.status == 2, "\(name)")
            #expect(bad.err == "[xq] use letters, digits, - and _ for a config name (not \"default\")\n", "\(name)")
        }

        let made = try await cli.run(["config", "new", "fast"])
        #expect(made.status == 0)
        #expect(made.err == "[xq] made \(fast.path). Edit it, then: xq config use fast\n")
        #expect(try Data(contentsOf: fast) == Data(contentsOf: cli.home.appendingPathComponent("config.json")))

        let twice = try await cli.run(["config", "new", "fast"])
        #expect(twice.status == 2)
        #expect(twice.err == "[xq] \(fast.path) already exists\n")

        let nope = try await cli.run(["config", "use", "nope"])
        #expect(nope.status == 2)
        #expect(nope.err == "[xq] no config named nope (xq config list; make one with xq config new nope)\n")

        let use = try await cli.run(["config", "use", "fast"])
        #expect(use.status == 0)
        #expect(use.err == "[xq] using the config fast (\(fast.path))\n")
        #expect(try await cli.run(["config", "list"]).out
                == "  default  \(cli.home.path)/config.json\n* fast  \(fast.path)\n")
        #expect(try await cli.run(["config", "path"]).out == fast.path + "\n")
        #expect(try await cli.run(["config"]).out.hasPrefix("user: fast  \(fast.path)  (chosen with xq config use)\n"))

        // XQ_CONFIG wins for one process
        let env = try await cli.run(["config"], env: ["XQ_CONFIG": "default"])
        #expect(env.out.hasPrefix("user: default  \(cli.home.path)/config.json  (XQ_CONFIG)\n"))
        let back = try await cli.run(["config", "use", "default"], env: ["XQ_CONFIG": "fast"])
        #expect(back.status == 0)
        #expect(back.err == "[xq] using the config default (\(cli.home.path)/config.json)\n"
                + "[xq] note: XQ_CONFIG is set in this shell and wins here\n")
        #expect(try await cli.run(["config", "path"]).out == cli.home.path + "/config.json\n")
    }

    @Test func configInitMakesAProjectFolderAndShowLaysItOver() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let app = try F.folder(cli, "MyApp")
        // Made where git or the current folder says (the real path), found again by walking up from the current folder
        let made = F.real(app) + "/.xq"
        let project = app.path + "/.xq"

        let r = try await cli.run(["config", "init"], cwd: app)
        #expect(r.status == 0)
        #expect(r.err == "[xq] made \(made): add keys to config.json, put policy scripts in policies/, and commit the folder\n")
        #expect(try String(contentsOfFile: project + "/config.json", encoding: .utf8) == "{\n}\n")
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: project + "/policies", isDirectory: &isDir) && isDir.boolValue)

        // Again: the project's keys are kept
        try write(#"{"slots": 3}"#, to: URL(fileURLWithPath: project + "/config.json"))
        #expect(try await cli.run(["config", "init"], cwd: app).status == 0)
        #expect(try String(contentsOfFile: project + "/config.json", encoding: .utf8) == #"{"slots": 3}"#)

        let show = try await cli.run(["config", "show"], cwd: app)
        #expect(show.status == 0)
        let lines = show.out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == "user: default  \(cli.home.path)/config.json  (default)")
        #expect(lines.contains("project: \(project)/config.json"))
        #expect(lines.contains(#"{"slots": 3}"#))
        #expect(show.out.contains("in use here:\n{\n  \"slots\" : 3,\n  \"watch\" : [\n    \"no-such-process\"\n  ]\n}\n"))
    }

    @Test func configInitFailsWhereItCannotWrite() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let locked = try F.folder(cli, "Locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let r = try await cli.run(["config", "init"], cwd: locked)
        #expect(r.status == 2)
        #expect(r.err.hasPrefix("[xq] "))
        #expect(!FileManager.default.fileExists(atPath: locked.appendingPathComponent(".xq").path))
    }

    // MARK: policy list and use

    @Test func policyListShowsBuiltInBundledAndOwnPolicies() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        try write("// mine — always one more\nfunction decide(ctx) { return true }\n",
                  to: cli.home.appendingPathComponent("policies/mine.js"))
        for args in [["policy"], ["policy", "list"]] {
            let r = try await cli.run(args)
            #expect(r.status == 0)
            #expect(r.err.isEmpty)
            let lines = r.out.split(separator: "\n").map(String.init)
            #expect(lines.first == "* cores  [built-in]  " + Policy.builtins[0].summary)
            #expect(lines.contains("  sims  [built-in]  " + Policy.builtins[1].summary))
            #expect(lines.contains("  agent  [built-in]  " + Policy.builtins[2].summary))
            #expect(lines.contains("  mine  [user]  always one more"))
            #expect(lines.contains("  eager  [bundled]  an experiment: let jobs in as fast as memory allows (no start-up wait, no CPU check)."))
        }
        let env = try await cli.run(["policy", "list"], env: ["XQ_POLICY": "mine"])
        #expect(env.out.contains("\n* mine  [user]  always one more\n"))
        #expect(env.out.hasPrefix("  cores  [built-in]"))
        #expect(env.err == "[xq] XQ_POLICY is set in this shell\n")
    }

    @Test func policyUseWritesTheUserConfig() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let config = cli.home.appendingPathComponent("config.json")

        let nope = try await cli.run(["policy", "use", "nope"])
        #expect(nope.status == 2)
        #expect(nope.err == "[xq] no policy named nope (\(cli.home.path)/policies/nope.js does not exist; see xq policy list)\n")
        #expect(json(config)["policy"] == nil)

        let sims = try await cli.run(["policy", "use", "sims"])
        #expect(sims.status == 0)
        #expect(sims.err == "[xq] using the policy sims (config default)\n")
        #expect(json(config)["policy"] as? String == "sims")
        #expect(json(config)["watch"] as? [String] == ["no-such-process"], "other keys are kept")
        #expect(try await cli.run(["policy"]).out.contains("\n* sims  [built-in]"))

        #expect(try await cli.run(["policy", "use", "eager"]).status == 0)
        #expect(json(config)["policy"] as? String == "eager")

        // cores is the default, so it needs no key
        #expect(try await cli.run(["policy", "use", "cores"]).status == 0)
        #expect(json(config)["policy"] == nil)
    }

    @Test func policyUseForAProject() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let app = try F.folder(cli, "MyApp")
        // Made where git or the current folder says (the real path), found again by walking up from the current folder
        let made = F.real(app) + "/.xq"
        let project = app.path + "/.xq"
        try write("// mine — always one more\nfunction decide(ctx) { return true }\n",
                  to: cli.home.appendingPathComponent("policies/mine.js"))

        for name in ["eager.js", "policies/eager"] {
            let path = try await cli.run(["policy", "use", "--project", name], cwd: app)
            #expect(path.status == 2, "\(name)")
            #expect(path.err == "[xq] give a policy name with --project (put the script in the project's .xq/policies/ and use its name)\n")
        }

        let eager = try await cli.run(["policy", "use", "--project", "eager"], cwd: app)
        #expect(eager.status == 0)
        #expect(eager.err == "[xq] this project uses the policy eager (\(made)/config.json)\n")
        #expect(json(URL(fileURLWithPath: project + "/config.json"))["policy"] as? String == "eager")
        #expect(json(cli.home.appendingPathComponent("config.json"))["policy"] == nil)
        // The project's policy wins inside it
        #expect(try await cli.run(["policy"], cwd: app).out.contains("\n* eager  [bundled]"))

        // A script only the user has is worth a note
        let mine = try await cli.run(["policy", "use", "--project", "mine"], cwd: app)
        #expect(mine.status == 0)
        #expect(mine.err == "[xq] this project uses the policy mine (\(project)/config.json)\n"
                + "[xq] note: mine is only in your \(cli.home.path)/policies/mine.js; copy it to \(project)/policies/ and commit it, "
                + "or others in the project will not have it\n")

        // The user's choice, made inside the project, does not win there
        let user = try await cli.run(["policy", "use", "sims"], cwd: app)
        #expect(user.status == 0)
        #expect(user.err == "[xq] using the policy sims (config default)\n"
                + "[xq] note: this project's \(project)/config.json sets its own policy, which wins here\n")
        #expect(json(cli.home.appendingPathComponent("config.json"))["policy"] as? String == "sims")

        let missing = try await cli.run(["policy", "use", "--project", "nope"], cwd: app)
        #expect(missing.status == 2)
        #expect(missing.err.hasPrefix("[xq] no policy named nope ("))
    }

    // MARK: policy check

    @Test func policyCheckUnderTheAgentPolicy() async throws {
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "policy": "agent", "agentTimeoutSeconds": 120}"#)
        defer { cli.remove() }
        let configs = cli.home.appendingPathComponent("configs")
        try write(#"{"watch": ["no-such-process"], "policy": "agent"}"#, to: configs.appendingPathComponent("forever.json"))
        try write(#"{"watch": ["no-such-process"], "maxSlots": 1}"#, to: configs.appendingPathComponent("one.json"))
        let r = try await cli.run(["policy", "check"])
        #expect(r.status == 0)
        let lines = r.out.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines.first == "agent (built-in): beyond slots, each job waits until it is admitted (xq admit, or the MCP tool admit); "
                + "after 120 s the cores rule decides")
        #expect(lines.last?.hasPrefix("the cores rule alone: ") == true)

        // Without a timeout, only an admit lets a job in
        let forever = try await cli.run(["policy", "check"], env: ["XQ_CONFIG": "forever"])
        #expect(forever.out.hasPrefix("agent (built-in): beyond slots, each job waits until it is admitted "
                                      + "(xq admit, or the MCP tool admit)\nthe cores rule alone: "))
        try write(#"{"watch": ["no-such-process"], "policy": "agent", "policyOptions": {"autoAdmit": [{"label": "MyApp"}, 3]}}"#,
                  to: configs.appendingPathComponent("rules.json"))
        let two = try await cli.run(["policy", "check"], env: ["XQ_CONFIG": "rules"])
        #expect(two.out.hasPrefix("agent (built-in): beyond slots, each job waits until it is admitted (xq admit, or the MCP "
                                  + "tool admit) or a rule in policyOptions.autoAdmit matches it\nauto-admit: 2 rules in "
                                  + "policyOptions.autoAdmit (rule 2 never matches: it is not an object of conditions)\n"), "\(two.out)")

        // With a job waiting, its blocker
        let first = try await F.Sleeper()
        defer { first.stop() }
        let second = try await F.Sleeper()
        defer { second.stop() }
        try F.update(cli) { s in
            s.jobs = [F.job(1, "MyApp", cwd: "/Users/u/MyApp", pid: first.pid, running: true),
                      F.job(2, "Widgets", cwd: "/Users/u/Widgets", pid: second.pid)]
            s.nextId = 3
        }
        let waiting = try await cli.run(["policy", "check"])
        #expect(waiting.out.hasPrefix("agent (built-in): wait: waiting for an agent to admit it (xq admit 2, or the MCP tool admit)"))
        #expect(!waiting.out.contains("auto-admit"), "without rules, nothing about them")

        // Rules in policyOptions.autoAdmit: which one matches #2, or why none does, and what is wrong with a rule
        try write(#"""
            {"watch": ["no-such-process"], "policy": "agent", "policyOptions": {"autoAdmit": [
              {"label": "MyApp"}, {"label": "Widgets", "minAvailableGB": 100000}, {"label": "Widgets", "maxRunnning": 3}]}}
            """#, to: configs.appendingPathComponent("rules.json"))
        let rules = try await cli.run(["policy", "check"], env: ["XQ_CONFIG": "rules"])
        #expect(rules.out.contains("\nauto-admit: no rule matches (MyApp: the label does not start with \"MyApp\"; Widgets: "),
                "\(rules.out)")
        #expect(rules.out.contains("; Widgets: unknown key maxRunnning (a rule may have name, label"))
        #expect(rules.out.hasSuffix("): beyond slots it waits for an admit\n"))
        try write(#"{"watch": ["no-such-process"], "policy": "agent", "policyOptions": {"autoAdmit": [{"label": "Widgets", "maxRunning": 2}]}}"#,
                  to: configs.appendingPathComponent("rules.json"))
        let matches = try await cli.run(["policy", "check"], env: ["XQ_CONFIG": "rules"])
        #expect(matches.out == "agent (built-in): one more fits\nauto-admit: rule Widgets matches (1 running): it is admitted "
                + "beyond slots once nothing else stops it\n", "\(matches.out)")

        // Another built-in policy, named for the check only: the blocker of the job that waits
        let sims = try await cli.run(["policy", "check", "sims"], env: ["XQ_CONFIG": "one"])
        #expect(sims.status == 0)
        #expect(sims.out == "sims (built-in): wait: #1 MyApp (MyApp) running (slots: 1)\n")
        // A hold shows as the reason to wait
        let held = try await cli.run(["hold", "2", "--reason", "after lunch"], env: ["XQ_CONFIG": "one"])
        #expect(held.status == 0, "\(held.err)")
        let cores = try await cli.run(["policy", "check", "cores"], env: ["XQ_CONFIG": "one"])
        #expect(cores.out == "cores (built-in): wait: held (xq hold): after lunch (until xq admit 2 or xq release 2)\n")
        // An admitted job starts at its next check, whatever the rule says about room
        let admitted = try await cli.run(["admit", "2"], env: ["XQ_CONFIG": "one"])
        #expect(admitted.status == 0, "\(admitted.err)")
        let now = try await cli.run(["policy", "check", "cores"], env: ["XQ_CONFIG": "one"])
        #expect(now.out == "cores (built-in): one more fits\n")
    }

    @Test func policyCheckRunsAScript() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let policies = cli.home.appendingPathComponent("policies")
        try write(#"function decide(ctx) { return { allow: true, reason: "room for " + ctx.slots } }"#,
                  to: policies.appendingPathComponent("allow.js"))
        try write(#"function decide(ctx) { return { allow: false, reason: "not now" } }"#, to: policies.appendingPathComponent("deny.js"))
        try write("function decide(ctx) { return false }", to: policies.appendingPathComponent("no.js"))
        try write("function decide(ctx) { return true }", to: policies.appendingPathComponent("yes.js"))
        try write("function decide(ctx) { }", to: policies.appendingPathComponent("nothing.js"))
        try write(#"function decide(ctx) { throw new Error("boom") }"#, to: policies.appendingPathComponent("broken.js"))

        let allow = try await cli.run(["policy", "check", "allow"])
        #expect(allow.status == 0)
        #expect(allow.out.hasPrefix("ctx:\n{\n"))
        #expect(allow.out.contains("\"occupied\" : 0"))
        #expect(allow.out.hasSuffix("\n\(policies.path)/allow.js:\none more fits (room for 1)\n"))

        let quiet = try await cli.run(["policy", "check", "allow", "--quiet"])
        #expect(quiet.out == "\(policies.path)/allow.js:\none more fits (room for 1)\n")

        // A path works as a name
        let path = try await cli.run(["policy", "check", policies.appendingPathComponent("deny.js").path, "--quiet"])
        #expect(path.out == "\(policies.path)/deny.js:\nwait: not now\n")

        #expect(try await cli.run(["policy", "check", "no", "--quiet"]).out == "\(policies.path)/no.js:\nwait: no.js decided to wait\n")
        #expect(try await cli.run(["policy", "check", "yes", "--quiet"]).out == "\(policies.path)/yes.js:\none more fits\n")

        let nothing = try await cli.run(["policy", "check", "nothing", "--quiet"])
        #expect(nothing.status == 0)
        #expect(nothing.out.hasPrefix("\(policies.path)/nothing.js:\nreturned nothing, so the built-in rule: "))

        let broken = try await cli.run(["policy", "check", "broken", "--quiet"])
        #expect(broken.status == 1)
        #expect(broken.err == "[xq] the policy failed: broken.js: Error: boom\n")

        let missing = try await cli.run(["policy", "check", "missing", "--quiet"])
        #expect(missing.status == 1)
        #expect(missing.err == "[xq] the policy failed: cannot read missing.js\n")

        // The policy in use, when none is named
        #expect(try await cli.run(["policy", "use", "deny"]).status == 0)
        #expect(try await cli.run(["policy", "check", "--quiet"]).out == "\(policies.path)/deny.js:\nwait: not now\n")
    }

    // MARK: log

    /// Only the argument checks: showing the log needs the unified log of the Mac
    @Test func logRefusesBadArguments() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let follow = try await cli.run(["log", "--follow", "--last", "10m"])
        #expect(follow.status == 64)
        #expect(follow.err.contains("--last does not work with --follow"))

        let last = try await cli.run(["log", "--last", "10x"])
        #expect(last.status == 64)
        #expect(last.err.contains("--last must be a number with s, m, h or d (10m, 2h), or \"boot\": 10x"))

        let category = try await cli.run(["log", "--category", "nope"])
        #expect(category.status == 64)
        #expect(category.err.contains("unknown category: nope (\(Log.categories.joined(separator: ", ")))"))

        let help = try await cli.run(["log", "--help"])
        #expect(help.status == 0)
        #expect(help.out.contains("subsystem \(Log.mainSubsystem)"))
    }
}
