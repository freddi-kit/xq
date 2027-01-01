import Foundation
import Testing
@testable import XQCore

/// xq run borrows the simulators that xcodebuild's -destination names, and says when it cannot tell
struct DestinationsTests {
    let sims = [
        Sim(udid: "AAAA-1", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-4", booted: false),
        Sim(udid: "AAAA-2", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false),
        Sim(udid: "BBBB-1", name: "iPad Pro 11-inch (M5)", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: true),
        Sim(udid: "CCCC-1", name: "Apple Vision Pro", runtime: "com.apple.CoreSimulator.SimRuntime.xrOS-27-0", booted: false),
    ]

    func find(_ line: String...) -> Destinations.Found { Destinations.find(line, in: sims) }

    @Test func byIdAndByName() {
        #expect(find("xcodebuild", "-scheme", "MyApp", "-destination", "id=bbbb-1", "test").sims.map(\.udid) == ["BBBB-1"])
        // By name, the newest OS unless OS= names one
        #expect(find("xcodebuild", "-destination", "platform=iOS Simulator,name=iPhone 17e", "test").sims.map(\.udid) == ["AAAA-2"])
        #expect(find("xcodebuild", "-destination", "platform=iOS Simulator,name=iPhone 17e,OS=26.4", "test").sims.map(\.udid) == ["AAAA-1"])
        #expect(find("xcodebuild", "-destination", "platform=iOS Simulator,name=iPhone 17e,OS=latest", "test").sims.map(\.udid) == ["AAAA-2"])
        #expect(find("xcodebuild", "-destination", "platform=visionOS Simulator,name=Apple Vision Pro", "test").sims.map(\.udid) == ["CCCC-1"])
        // Several destinations borrow several; xcrun and env may come first; -destination=
        let two = find("env", "A=1", "xcrun", "xcodebuild", "-destination", "id=AAAA-1",
                       "-destination=platform=iOS Simulator,name=iPad Pro 11-inch (M5)", "test")
        #expect(two.sims.map(\.udid) == ["AAAA-1", "BBBB-1"] && two.unsure == nil)
    }

    /// xcodebuild also takes name= without platform=
    @Test func byNameWithoutPlatform() {
        #expect(find("xcodebuild", "-destination", "name=iPhone 17e", "test").sims.map(\.udid) == ["AAAA-2"])
        #expect(find("xcodebuild", "-destination", "name=iPhone 17e,OS=26.4", "test").sims.map(\.udid) == ["AAAA-1"])
        // The name of a device or of a Mac is no simulator
        #expect(find("xcodebuild", "-destination", "name=My iPhone", "test") == .init())
        // With another platform the name is not a simulator's, even when one is called the same
        #expect(find("xcodebuild", "-destination", "platform=iOS,name=iPhone 17e", "test") == .init())
    }

    @Test func needsNone() {
        #expect(find("xcodebuild", "-scheme", "MyApp", "build") == .init())
        #expect(find("xcodebuild", "-destination", "generic/platform=iOS Simulator", "build") == .init())
        #expect(find("xcodebuild", "-destination", "generic/platform=iOS", "archive") == .init())
        #expect(find("xcodebuild", "-destination", "platform=macOS", "test") == .init())
        // A device by id
        #expect(find("xcodebuild", "-destination", "platform=iOS,id=00008110-000A", "test") == .init())
    }

    @Test func cannotTell() {
        #expect(find("Tools/uitest.sh", "iPhone 17e").unsure?.contains("uitest.sh is not xcodebuild") == true)
        #expect(find("xcodebuild", "-scheme", "MyApp", "test").unsure == "xcodebuild runs tests without -destination")
        #expect(find("xcodebuild", "-destination", "platform=iOS Simulator,name=iPhone 99", "test").unsure != nil)
        #expect(find("xcodebuild", "-destination", "platform=iOS Simulator,id=DEAD-BEEF", "test").unsure != nil)
        #expect(find("xcodebuild", "-destination", "platform=iOS Simulator,OS=27.0", "test").unsure != nil)
        // What it can read is still borrowed
        let mixed = find("xcodebuild", "-destination", "id=AAAA-1", "-destination", "platform=iOS Simulator,name=iPhone 99", "test")
        #expect(mixed.sims.map(\.udid) == ["AAAA-1"] && mixed.unsure != nil)
    }

    /// state.json written by this version keeps the note; older ones read without it
    @Test func jobKeepsTheNote() throws {
        var j = Job(id: 3, label: "MyApp UI tests", cwd: "/Users/u/MyApp", argv: ["Tools/uitest.sh"], wrapperPid: 10, sims: [])
        j.notes = [.init("simUnknown", "uitest.sh is not xcodebuild, so no simulator is borrowed")]
        let back = try JSONDecoder().decode(Job.self, from: try JSONEncoder().encode(j))
        #expect(back.notes == j.notes && back.simsUnknown)
        #expect(j.notes[0].line == "note simUnknown: uitest.sh is not xcodebuild, so no simulator is borrowed")
        let notes = XQMCP.jobJSON(back)["notes"] as? [[String: String]]
        #expect(notes == [["kind": "simUnknown", "text": "uitest.sh is not xcodebuild, so no simulator is borrowed"]])
        #expect(XQMCP.jobJSON(Job(id: 4, label: "x", cwd: "/", argv: ["xcodebuild"], wrapperPid: 10, sims: []))["notes"] == nil)
    }
}

/// xq run --sim, xq take --sim and the MCP tool take name simulators the same way
struct PickTests {
    let sims = [
        Sim(udid: "AAAA-1", name: "iPhone 17e", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false),
        Sim(udid: "BBBB-1", name: "iPad Pro 11-inch (M5)", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", booted: false),
    ]

    @Test func namesUdidsPrefixesAndAll() throws {
        var config = Config()
        #expect(try Sims.pick(["iPhone 17e", "bbbb", "AAAA-1"], in: sims, config: config).sims.map(\.udid) == ["AAAA-1", "BBBB-1"])
        #expect(throws: Sims.PickError.noSuch("iPhone 99")) { try Sims.pick(["iPhone 99"], in: sims, config: config) }
        config.neverUse = ["bbbb-1"]
        #expect(throws: Sims.PickError.neverLent(sims[1])) { try Sims.pick(["BBBB-1"], in: sims, config: config) }
        #expect("\(Sims.PickError.neverLent(sims[1]))" == "iPad Pro 11-inch (M5) (BBBB-1) is never lent (neverUse in the config)")
        // all: every one but neverUse
        let all = try Sims.pick(["All"], in: sims, config: config)
        #expect(all.all && all.sims.map(\.udid) == ["AAAA-1"])
    }
}
