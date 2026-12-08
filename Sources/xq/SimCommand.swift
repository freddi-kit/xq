import ArgumentParser
import Foundation
import os
import XQCore

struct SimCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sim",
        abstract: "List, borrow and return simulators.",
        subcommands: [List.self, Take.self, Give.self, Idle.self, Tidy.self],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "All simulators and who borrowed them.")

        func run() async throws {
            let snap = await Snapshot.take(policy: false)
            for s in snap.sims { output(Format.simLine(s, in: snap)) }
        }
    }

    struct Take: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Borrow one simulator and print its UDID.",
            discussion: """
                Boots it if it is shut down. The loan ends after --minutes (default: leaseMinutes in the config), \
                or when the --owner process exits (scripts: --owner $$).
                """)

        @Argument(help: "Simulator name or UDID.")
        var simulator: String

        @Option(name: [.customLong("label"), .customShort("l")], help: "Who borrows it and why.")
        var label: String?

        @Option(help: "Minutes to borrow it for.")
        var minutes: Int?

        @Flag(help: "Wait until it can be lent instead of failing.")
        var wait = false

        @Option(help: "Return it when this process exits.")
        var owner: Int32?

        @Flag(name: .customLong("no-boot"), help: "Do not boot it.")
        var noBoot = false

        func run() async throws {
            let minutes = self.minutes ?? Store.config().leaseMinutes
            let sims = await Sims.list()
            guard let sim = Sims.resolve(simulator, in: sims) else { fail("no such simulator: \(simulator)") }
            let lab = label ?? "by hand in \((FileManager.default.currentDirectoryPath as NSString).lastPathComponent)"
            // inside xq run --sim: a simulator the job already borrowed is used as it is
            let parentJob = ProcessInfo.processInfo.environment["XQ_JOB_ID"].flatMap(Int.init)
            if let j = parentJob, Store.readState().leases.contains(where: { $0.udid == sim.udid && $0.jobId == j }) {
                say("\(sim.name) is already borrowed by #\(j); using it as it is")
                output(sim.udid)
                return
            }
            var last = ""
            let owner = self.owner
            while true {
                let procs = await ProcTable.current()
                let cfg = Store.config()
                let why: String?
                do {
                    why = try Control.lend(sim, label: lab, minutes: minutes, owner: owner, sims: sims, procs: procs, config: cfg)
                } catch {
                    fail("cannot write the state: \(error)")
                }
                guard let why else { break }
                if !wait || cfg.neverUse.contains(sim.udid) { fail("\(sim.name) cannot be lent — \(why)", code: 1) }
                if why != last { say("\(sim.name): waiting — \(why)"); last = why }
                try? await Task.sleep(for: .seconds(3))
            }
            if !noBoot, await Sims.list().first(where: { $0.udid == sim.udid })?.booted == false {
                say("booting \(sim.name)")
                await Sims.boot(sim.udid, xcode: try? await Xcodes.resolve())
            }
            say("borrowed \(sim.name) (\(sim.os)) for \(minutes) min. Return it with: xq sim give \(sim.udid.prefix(8))")
            Log.sims.notice("""
                lent \(sim.name, privacy: .public) (\(sim.udid, privacy: .public)) to \(lab, privacy: .public) \
                for \(minutes, privacy: .public) min\(owner.map { ", owner pid \($0)" } ?? "", privacy: .public)
                """)
            output(sim.udid)
        }
    }

    struct Give: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Return a borrowed simulator.")

        @Argument(help: "Simulator name or UDID (a prefix is enough).")
        var simulator: String

        @Flag(help: "Also return one that a running job borrowed.")
        var force = false

        func run() throws {
            do {
                let hits = try Control.give(simulator, force: force)
                say("returned " + hits.map(\.name).joined(separator: ", "))
            } catch XQError.sim(let why) {
                fail(why + (why.contains("borrowed by the job") ? " (use --force to return it)" : ""), code: 1)
            } catch {
                fail("\(error)")
            }
        }
    }

    struct Idle: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Shut down unused simulators now (what the menu bar does every 15 s).",
            discussion: "Ones not yet unused for idleShutdownMinutes show how long is left.")

        func run() async throws {
            let stopped = await Sims.shutdownIdle(sims: await Sims.list())
            for s in stopped { say("shut down: \(s.name) (\(s.os)) \(s.udid.prefix(8))") }
            let snap = await Snapshot.take(policy: false)
            for s in snap.sims where s.booted { output(Format.simLine(s, in: snap)) }
        }
    }

    struct Tidy: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "When nothing runs, shut down every booted simulator nobody borrowed (except keepBooted).")

        @Flag(help: "Really shut them down (otherwise only list them).")
        var yes = false

        func run() async throws {
            let snap = await Snapshot.take(policy: false)
            if !snap.idle { fail("jobs are running or waiting, so nothing is shut down (see xq status)", code: 1) }
            let leased = Set(snap.state.leases.map(\.udid))
            let targets = snap.sims.filter { $0.booted && !leased.contains($0.udid) && !snap.config.keepBooted.contains($0.udid) }
            if targets.isEmpty { say("no simulator to shut down"); return }
            let xcode = try? await Xcodes.resolve()
            for t in targets {
                if yes {
                    await Sims.shutdown(t.udid, xcode: xcode)
                    say("shut down: \(t.name) (\(t.os)) \(t.udid.prefix(8))")
                } else {
                    say("would shut down: \(t.name) (\(t.os)) \(t.udid.prefix(8))")
                }
            }
            if !yes { say("listed only. To shut them down: xq sim tidy --yes") }
        }
    }
}
