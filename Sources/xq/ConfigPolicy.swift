import ArgumentParser
import Foundation
import XQCore

// MARK: - config

struct ConfigCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show and switch config files.",
        discussion: """
            Your settings live in ~/.xq: config.json (named default), more config files in configs/<name>.json, \
            and your policy scripts in policies/. The config file in use is chosen by XQ_CONFIG (a name or a path) \
            for one process, otherwise by `xq config use` or the menu bar.

            A project can keep its own settings in a .xq folder at its root (see `xq config init`). \
            The keys in .xq/config.json replace yours for commands run inside the project, and .xq/policies/ comes first.
            """,
        subcommands: [Show.self, List.self, Use.self, New.self, Init.self, Path.self],
        defaultSubcommand: Show.self
    )

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "The config files in use, their contents, and the result.")

        func run() throws {
            let a = Store.activeConfig
            output("user: \(a.name)  \(Store.configURL.path)  (\(a.source))")
            output((try? String(contentsOf: Store.configURL, encoding: .utf8)) ?? "(missing)")
            guard let p = Settings.current.projectConfigURL else { return }
            output("project: \(p.path)")
            output((try? String(contentsOf: p, encoding: .utf8)) ?? "(missing)")
            if let data = try? JSONSerialization.data(withJSONObject: Store.rawConfig(), options: [.prettyPrinted, .sortedKeys]) {
                output("in use here:")
                output(String(decoding: data, as: UTF8.self))
            }
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "All config files (* marks the one in use).")

        func run() throws {
            let active = Store.activeConfig.name
            for n in Store.configNames() { output("\(n == active ? "*" : " ") \(n)  \(Store.configURL(named: n).path)") }
        }
    }

    struct Use: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Switch to another config file for everyone.")

        @Argument(help: "A name from xq config list.")
        var name: String

        func run() throws {
            do { try Store.useConfig(name) } catch { fail("\(error)") }
            say("using the config \(name) (\(Store.configURL(named: name).path))")
            if ProcessInfo.processInfo.environment["XQ_CONFIG"] != nil { say("note: XQ_CONFIG is set in this shell and wins here") }
        }
    }

    struct New: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Make a new config file as a copy of the one in use.")

        @Argument(help: "Name of the new config (letters, digits, - and _).")
        var name: String

        func run() throws {
            do {
                let url = try Store.newConfig(name)
                say("made \(url.path). Edit it, then: xq config use \(name)")
            } catch { fail("\(error)") }
        }
    }

    struct Init: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a .xq folder for this project (at the top of the git repository, or here).",
            discussion: "It gets an empty config.json (add only the keys this project changes) and a policies/ folder.")

        func run() async throws {
            let dir = await Settings.newProjectDirectory()
            let fm = FileManager.default
            let config = dir.appendingPathComponent("config.json")
            do {
                try fm.createDirectory(at: dir.appendingPathComponent("policies"), withIntermediateDirectories: true)
                if !fm.fileExists(atPath: config.path) { try Data("{\n}\n".utf8).write(to: config) }
            } catch { fail("\(error)") }
            say("made \(dir.path): add keys to config.json, put policy scripts in policies/, and commit the folder")
        }
    }

    struct Path: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the path of the config file in use.")

        func run() throws { output(Store.configURL.path) }
    }
}

// MARK: - policy

struct PolicyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "policy",
        abstract: "Choose and try the rule that decides whether one more job fits.",
        discussion: """
            Built-in policies: cores (CPU cores; the default), sims (count of jobs from memory, no CPU), and agent \
            (an agent or a person admits each job, and each simulator to boot for a loan, beyond slots with the MCP tool admit or xq admit; \
            agentTimeoutSeconds in the config lets the cores rule decide after a while).

            Script policies are JavaScript files with a decide(ctx) function. A name is looked up in the project's \
            .xq/policies/, then ~/.xq/policies/, then the policies that come with xq. See docs/policies.md.

            The policy in use comes from XQ_POLICY for one process, then the project's .xq/config.json, \
            then your config (`xq policy use` or the menu bar).
            """,
        subcommands: [List.self, Use.self, Check.self],
        defaultSubcommand: List.self
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "All policies (* marks the one in use).")

        func run() throws {
            let current = Policy.name(Store.config())
            for c in Policy.choices() {
                output("\(c.name == current ? "*" : " ") \(c.name)  [\(c.kind)]  \(c.summary)")
            }
            if ProcessInfo.processInfo.environment["XQ_POLICY"] != nil { say("XQ_POLICY is set in this shell") }
        }
    }

    struct Use: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Use a policy (written to the config in use, or to the project's).")

        @Argument(help: "A name from xq policy list, or a path to a .js file.")
        var name: String

        @Flag(help: "Write it to this project's .xq/config.json instead of your own config.")
        var project = false

        func run() async throws {
            if project {
                // A project's config is shared, so it names a policy, never a path on this Mac
                if name.contains("/") || name.hasSuffix(".js") {
                    fail("give a policy name with --project (put the script in the project's .xq/policies/ and use its name)")
                }
                var dir = Settings.projectDirectory()
                if dir == nil { dir = await Settings.newProjectDirectory() }
                guard let dir else { return }
                let file = dir.appendingPathComponent("config.json")
                do { try Policy.use(name, in: file) } catch { fail("\(error)") }
                say("this project uses the policy \(name) (\(file.path))")
                let settings = Settings(project: dir, user: Settings.userDirectory, bundled: Settings.bundledPoliciesDirectory)
                if let script = settings.policyScripts().first(where: { $0.name == name }), script.kind == "user" {
                    say("note: \(name) is only in your \(script.url.path); copy it to \(dir.path)/policies/ and commit it, "
                        + "or others in the project will not have it")
                }
            } else {
                do { try Policy.use(name) } catch { fail("\(error)") }
                say("using the policy \(name) (config \(Store.activeConfig.name))")
                if let p = Settings.current.projectConfigURL, Settings.readJSON(p)["policy"] != nil {
                    say("note: this project's \(p.path) sets its own policy, which wins here")
                }
            }
        }
    }

    struct Check: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a policy against the current state and print the ctx it gets and its answer.")

        @Argument(help: "A policy name or a .js path (default: the one in use).")
        var name: String?

        @Flag(help: "Do not print the ctx.")
        var quiet = false

        func run() async throws {
            var cfg = Store.config()
            if let name { cfg.policy = Policy.normalize(name) }
            async let measuring = Resources.sampled()
            let procs = await ProcTable.current()
            let machine = await measuring
            let state = Store.readState()
            let job = state.waiting.first
            let builtin = Scheduler.builtinRule(for: job, state: state, procs: procs, config: cfg, resources: machine)
            if Policy.byAgent(cfg), job == nil {
                let t = cfg.agentTimeoutSeconds
                output("agent (built-in): beyond slots, each job waits until it is admitted (xq admit, or the MCP tool admit)"
                       + (cfg.autoAdmit.isEmpty ? "" : " or a rule in policyOptions.autoAdmit matches it")
                       + (t > 0 ? String(format: "; after %g s the cores rule decides", t) : ""))
                if !cfg.autoAdmit.isEmpty { output("auto-admit: " + AutoAdmit.summary(cfg.autoAdmit)) }
                output("the cores rule alone: " + (builtin.map { "wait: \($0.text)" } ?? "one more fits"))
                return
            }
            guard Policy.isCustom(cfg) else {
                // With a job waiting, its own blocker (nil: it starts, for example once admitted); with none, the rule alone
                let said = job.map { Scheduler.blocker(for: $0.id, state: state, procs: procs, config: cfg, resources: { machine }) }
                    ?? builtin
                output("\(Policy.name(cfg)) (built-in): " + (said.map { "wait: \($0.text)" } ?? "one more fits"))
                if Policy.byAgent(cfg), !cfg.autoAdmit.isEmpty, let job {
                    output(AutoAdmit.explain(job, state: state, procs: procs, config: cfg, resources: machine).text)
                }
                return
            }
            let ctx = Policy.context(job: job, state: state, procs: procs, config: cfg, resources: machine, builtin: builtin)
            if !quiet, let data = try? JSONSerialization.data(withJSONObject: ctx, options: [.prettyPrinted, .sortedKeys]) {
                output("ctx:")
                output(String(decoding: data, as: UTF8.self))
            }
            if let url = Policy.url(cfg) { output("\(url.path):") }
            let outcome = await Policy.decide(config: cfg, context: ctx)
            switch outcome {
            case .decided(let d): output(d.allow ? "one more fits" + (d.reason.isEmpty ? "" : " (\(d.reason))") : "wait: \(d.reason)")
            case .builtin: output("returned nothing, so the built-in rule: " + (builtin.map { "wait: \($0.text)" } ?? "one more fits"))
            case .failed(let why): fail("the policy failed: \(why)", code: 1)
            }
        }
    }
}
