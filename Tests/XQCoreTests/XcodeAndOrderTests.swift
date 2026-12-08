import Foundation
import Testing
@testable import XQCore

@Suite struct XcodeAndOrderTests {
    /// Jumping the queue moves a job to the front of the waiting jobs. Running jobs stay as they are
    @Test func cutInGoesToTheFrontOfTheWaiting() {
        var s = State()
        s.jobs = (1...4).map { Job(id: $0, label: "j\($0)", cwd: "/w", argv: ["x"], wrapperPid: Int32($0 * 100), sims: []) }
        Scheduler.start(1, in: &s, sims: [])
        #expect(s.waiting.map(\.id) == [2, 3, 4])
        let a = s.moveToFront(4)
        #expect(a && s.waiting.map(\.id) == [4, 2, 3])
        let b = s.moveToFront(3)
        #expect(b && s.waiting.map(\.id) == [3, 4, 2])
        let c = s.moveToFront(1)
        #expect(!c, "a running job cannot jump the queue")
        let procs = ProcTable((1...4).map { Proc(pid: Int32($0 * 100), ppid: 1, args: "xq") })
        Scheduler.finish(1, status: 0, in: &s)
        #expect(Scheduler.blocker(for: 3, state: s, procs: procs, config: .single) == nil)
        #expect(Scheduler.blocker(for: 2, state: s, procs: procs, config: .single) == .ahead(s.jobs.first { $0.id == 3 }!))
    }

    /// Reads state.json from older versions (without order or xcode)
    @Test func readsOldState() throws {
        let old = #"{"nextId":3,"jobs":[{"id":2,"label":"a","cwd":"/w/p","argv":["x"],"wrapperPid":5,"phase":"waiting","sims":[],"created":"2026-12-09T00:00:00Z"}],"leases":[],"history":[]}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        let s = try d.decode(State.self, from: Data(old.utf8))
        #expect(s.jobs.first?.order == 2 && s.jobs.first?.xcode == nil && s.nextId == 3)
    }

    @Test func appPathFromDeveloperDir() {
        #expect(Xcodes.appPath(from: "/Applications/Xcode-beta.app/Contents/Developer") == "/Applications/Xcode-beta.app")
        #expect(Xcodes.appPath(from: "/Applications/Xcode.app/") == "/Applications/Xcode.app")
        #expect(Xcodes.appPath(from: "/Library/Developer/CommandLineTools") == nil)
    }

    /// Resolution order: --xcode → XQ_XCODE → DEVELOPER_DIR → xcode-select → search
    @Test func resolveOrder() async throws {
        guard let real = await Xcodes.installed().first else { return }   // cannot be tested on a machine without Xcode
        let dev = real.developerDir
        #expect(try await Xcodes.resolve(explicit: real.app, env: [:], selected: { nil }).source == "--xcode")
        #expect(try await Xcodes.resolve(env: ["XQ_XCODE": real.app], selected: { nil }).source == "XQ_XCODE")
        #expect(try await Xcodes.resolve(env: ["DEVELOPER_DIR": dev], selected: { nil }).source == "DEVELOPER_DIR")
        #expect(try await Xcodes.resolve(env: [:], selected: { dev }).source == "xcode-select")
        // If xcode-select points at CommandLineTools, search
        #expect(try await Xcodes.resolve(env: [:], selected: { "/Library/Developer/CommandLineTools" }).source == "search")
        // Can choose by version
        #expect(try await Xcodes.resolve(explicit: real.version, env: [:], selected: { nil }).app == real.app)
        // Asking for one that does not exist suggests installing Xcode
        await #expect(throws: XQError.self) { try await Xcodes.resolve(explicit: "/nowhere/Xcode.app", env: [:], selected: { nil }) }
        await #expect(throws: XQError.self) { try await Xcodes.resolve(explicit: "1.0", env: [:], selected: { nil }) }
        do {
            _ = try await Xcodes.resolve(explicit: "/nowhere/Xcode.app", env: [:], selected: { nil })
        } catch {
            #expect("\(error)".contains("Install Xcode"))
        }
    }
}
