import Foundation
import Testing
@testable import XQCore

/// Reading the simulator list, finding a simulator by what people type, and which ones a job or a turn names
@Suite struct SimsTests {
    static let ios27 = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
    static let ios9 = "com.apple.CoreSimulator.SimRuntime.iOS-9-3"
    static let ios10 = "com.apple.CoreSimulator.SimRuntime.iOS-10-0"

    let phone = Sim(udid: "AAAA1111-0000-0000-0000-000000000001", name: "iPhone 17e", runtime: ios27, booted: true)
    let oldPhone = Sim(udid: "AAAA2222-0000-0000-0000-000000000002", name: "iPhone 17e", runtime: ios9, booted: false)
    let midPhone = Sim(udid: "CCCC3333-0000-0000-0000-000000000003", name: "iPhone 17e", runtime: ios10, booted: false)
    let pad = Sim(udid: "BBBB1111-0000-0000-0000-000000000004", name: "iPad Pro 11-inch (M5)", runtime: ios27, booted: false)

    var all: [Sim] { [phone, oldPhone, midPhone, pad] }

    /// The OS as people read it: the runtime without its prefix, dashes in the version as dots
    @Test func osIsReadableFromTheRuntime() {
        #expect(phone.os == "iOS 27.0")
        #expect(Sim(udid: "u", name: "Watch", runtime: "com.apple.CoreSimulator.SimRuntime.watchOS-11-2-1", booted: false).os
            == "watchOS 11.2.1")
        #expect(Sim(udid: "u", name: "Odd", runtime: "custom", booted: false).os == "custom", "no dash: as it is")
        #expect(Sim(udid: "u", name: "Short", runtime: "iOS-27-0", booted: false).os == "iOS 27.0")
    }

    /// simctl's JSON: every device of every runtime, sorted by name then runtime; entries without a UDID or a name
    /// are skipped, and only "Booted" counts as booted
    @Test func parsesTheSimctlList() throws {
        let json: [String: Any] = [
            "devices": [
                Self.ios27: [
                    ["udid": "U-PAD", "name": "iPad Pro 11-inch (M5)", "state": "Shutdown"],
                    ["udid": "U-PHONE-27", "name": "iPhone 17e", "state": "Booted"],
                    ["name": "no udid", "state": "Booted"],
                    ["udid": "U-NONAME", "state": "Booted"],
                ],
                Self.ios10: [
                    ["udid": "U-PHONE-10", "name": "iPhone 17e", "state": "Booting"],
                ],
            ],
        ]
        let sims = Sims.parse(try JSONSerialization.data(withJSONObject: json))
        #expect(sims.map(\.udid) == ["U-PAD", "U-PHONE-10", "U-PHONE-27"])
        #expect(sims.map(\.booted) == [false, false, true])
        #expect(sims[1].runtime == Self.ios10)

        #expect(Sims.parse(Data("not json".utf8)).isEmpty)
        #expect(Sims.parse(Data(#"{"devices": "none"}"#.utf8)).isEmpty)
        #expect(Sims.parse(Data(#"{"other": {}}"#.utf8)).isEmpty)
        #expect(Sims.parse(Data("[1, 2]".utf8)).isEmpty)
    }

    /// By UDID (any case), by name (the newest OS, compared as numbers), or by the first characters of a UDID when
    /// only one simulator starts with them and at least four are given
    @Test func resolvesNamesUdidsAndPrefixes() {
        #expect(Sims.resolve(pad.udid, in: all) == pad)
        #expect(Sims.resolve(pad.udid.lowercased(), in: all) == pad)
        #expect(Sims.resolve("iPhone 17e", in: all) == phone, "iOS 27 is newer than iOS 10 and 9")
        #expect(Sims.resolve("iPhone 17e", in: [oldPhone, midPhone]) == midPhone, "10 is newer than 9, as numbers")
        #expect(Sims.resolve("BBBB", in: all) == pad)
        #expect(Sims.resolve("bbbb1111", in: all) == pad, "prefixes ignore case")
        #expect(Sims.resolve("AAAA", in: all) == nil, "two simulators start with AAAA")
        #expect(Sims.resolve("AAAA1", in: all) == phone)
        #expect(Sims.resolve("BBB", in: all) == nil, "too short to be a prefix")
        #expect(Sims.resolve("iphone 17e", in: all) == nil, "names are exact")
        #expect(Sims.resolve("Sketchbook", in: all) == nil)
        #expect(Sims.resolve("iPhone 17e", in: []) == nil)
    }

    /// Each key once, in the order given; "all" names every simulator outside neverUse; an unknown key or one in
    /// neverUse is refused
    @Test func picksTheSimulatorsAJobNames() throws {
        var config = Config()
        config.neverUse = [pad.udid.lowercased()]

        let picked = try Sims.pick(["iPhone 17e", "AAAA1111", "CCCC"], in: all, config: config)
        #expect(picked.sims == [phone, midPhone] && !picked.all)

        let none = try Sims.pick([], in: all, config: config)
        #expect(none.sims.isEmpty && !none.all)

        for word in ["all", "ALL"] {
            let every = try Sims.pick(["iPhone 17e", word], in: all, config: config)
            #expect(every.all && every.sims == [phone, oldPhone, midPhone], "\(word) leaves out the simulator in neverUse")
        }

        #expect(throws: Sims.PickError.noSuch("Widgets phone")) {
            try Sims.pick(["iPhone 17e", "Widgets phone"], in: all, config: config)
        }
        #expect(throws: Sims.PickError.neverLent(pad)) { try Sims.pick(["BBBB"], in: all, config: config) }

        #expect(Sims.PickError.noSuch("Widgets phone").description == "no such simulator: Widgets phone")
        #expect(Sims.PickError.neverLent(pad).description
            == "iPad Pro 11-inch (M5) (BBBB1111) is never lent (neverUse in the config)")
    }

    /// A process outside xq uses a simulator when its arguments name the UDID (in any case); the last such process
    /// is kept for each simulator
    @Test func findsWhoUsesASimulatorOutsideXq() {
        let procs = [
            Proc(pid: 10, ppid: 1, args: "/usr/bin/xcodebuild -scheme MyApp -destination id=\(phone.udid.lowercased()) test"),
            Proc(pid: 11, ppid: 1, args: "xcrun simctl io \(pad.udid) recordVideo /Users/u/clip.mov"),
            Proc(pid: 12, ppid: 1, args: "xcrun simctl io \(pad.udid) screenshot /Users/u/shot.png"),
            Proc(pid: 13, ppid: 1, args: "/usr/bin/xcodebuild -scheme Widgets build"),
        ]
        let users = Sims.usedBy(procs, sims: all)
        #expect(users.keys.sorted() == [phone.udid, pad.udid].sorted())
        #expect(users[phone.udid]?.pid == 10)
        #expect(users[pad.udid]?.pid == 12)
        #expect(Sims.usedBy([], sims: all).isEmpty)
        #expect(Sims.usedBy(procs, sims: []).isEmpty)
    }

    /// Idle shutdown first notes when a booted simulator became unused, and shuts nothing down until it has been
    /// unused for idleShutdownMinutes (made-up simulators, so simctl never runs)
    @Test func idleShutdownWaitsBeforeShuttingDown() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-idle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(#"{"watch": ["no-such-process"], "idleShutdownMinutes": 5}"#.utf8)
            .write(to: home.appendingPathComponent("config.json"))
        let booted = Sim(udid: "IDLE-0000-XQ-TEST-0001", name: "Sketchbook phone", runtime: Self.ios27, booted: true)
        let off = Sim(udid: "IDLE-0000-XQ-TEST-0002", name: "Sketchbook pad", runtime: Self.ios27, booted: false)
        try await Store.$home.withValue(home) {
            let first = await Sims.shutdownIdle(sims: [booted, off], procs: ProcTable([]))
            #expect(first.isEmpty)
            let since = try #require(Store.readState().simIdleSince[booted.udid])
            #expect(abs(since.timeIntervalSinceNow) < 60)
            #expect(Store.readState().simIdleSince[off.udid] == nil, "a shut-down simulator is not idle")
            #expect(Store.readState().leases.isEmpty)

            // With a real process table, still too early: the time it became unused is kept
            let again = await Sims.shutdownIdle(sims: [booted, off], procs: await ProcTable.current())
            #expect(again.isEmpty)
            #expect(Store.readState().simIdleSince[booted.udid] == since)

            // Lent: not idle any more
            try Store.update { s in s.leases = [Lease(udid: booted.udid, name: booted.name, label: "MyApp shots")] }
            #expect(await Sims.shutdownIdle(sims: [booted, off]).isEmpty)
            #expect(Store.readState().simIdleSince.isEmpty)
        }
    }
}

/// Fake simulators (XQ_FAKE_SIMULATORS), set only for a child xq: listing, and shutting down an idle one without simctl
@Suite(.serialized) struct FakeSimsTests {
    @Test func idleShutdownOfAFakeSimulator() async throws {
        let lone = CLI.lonePad()
        let pad = lone.udid
        let cli = try CLI(config: #"{"watch": ["no-such-process"], "idleShutdownMinutes": 1}"#, sims: [lone])
        defer { cli.remove() }
        #expect(cli.booted(pad))
        // Unused since long ago (idle.json is where xq keeps when each simulator became unused)
        try Data(#"{"\#(pad)": "2026-01-01T00:00:00Z"}"#.utf8).write(to: cli.home.appendingPathComponent("idle.json"))

        let idle = try await cli.run(["sim", "idle"])
        #expect(idle.status == 0, "\(idle.err)")
        #expect(idle.err.contains("shut down: iPad Pro 11-inch (M5) (iOS 27.0) \(pad.prefix(8))"), "\(idle.all)")
        #expect(!cli.booted(pad), "shut down in the file only")
        #expect(!idle.out.contains(pad.prefix(8)), "no booted simulator is left to list")
        try Store.$home.withValue(cli.home) {
            #expect(Store.readState().leases.isEmpty, "the lease held while shutting down is gone")
        }

        // Nothing more to shut down
        let again = try await cli.run(["sim", "idle"])
        #expect(again.status == 0 && !again.err.contains("shut down:"), "\(again.all)")
    }

    /// A missing or unreadable file lists no simulators, and nothing is borrowed from it
    @Test func aMissingFileListsNothing() async throws {
        let cli = try CLI()
        defer { cli.remove() }
        let missing = cli.home.appendingPathComponent("no-such-file.json").path
        let list = try await cli.run(["sim", "list"], env: ["XQ_FAKE_SIMULATORS": missing])
        #expect(list.status == 0, "\(list.err)")
        #expect(!list.out.contains("iPhone 17e"), "\(list.out)")

        try Data("not json".utf8).write(to: cli.simsFile)
        let broken = try await cli.run(["sim", "take", "iPhone 17e", "--no-wait"])
        #expect(broken.status != 0 && broken.err.contains("no such simulator"), "\(broken.all)")
    }
}
