import Foundation
import Testing
@testable import XQCore

/// What xq run takes as the command, and what it refuses before anything is queued
@Suite struct RunArgumentsTests {
    @Test func parse() {
        #expect(RunArguments.parse(["--help"]) == .help)
        #expect(RunArguments.parse(["-h"]) == .help)
        #expect(RunArguments.parse(["--lable", "x", "--", "make"]) == .unknownOption("--lable"))
        #expect(RunArguments.parse([]) == .missing)
        #expect(RunArguments.parse(["--"]) == .missing)
        // After -- everything is the command, --help included
        #expect(RunArguments.parse(["--", "xcodebuild", "-help"]) == .command(["xcodebuild", "-help"]))
        #expect(RunArguments.parse(["--", "--help"]) == .command(["--help"]))
        // Without --, the command starts at the first word that is not an option
        #expect(RunArguments.parse(["make", "--help"]) == .command(["make", "--help"]))
    }
}

/// xq run itself, with XQ_HOME in a temporary folder
@Suite(.serialized) struct RunCommandLineTests {
    struct Result {
        var status: Int32
        var out: String
        var err: String
    }

    static func xq(_ args: [String], home: URL) throws -> Result {
        let xq = try #require(MCPStdioTests.xq, "xq was not built")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: xq)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["XQ_HOME"] = home.path
        env["XQ_POLICY"] = nil
        env["XQ_CONFIG"] = nil
        env["XQ_JOB_ID"] = nil
        process.environment = env
        let out = Pipe.unshared(), err = Pipe.unshared()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self))
    }

    @Test func helpAndMistakesQueueNothing() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("xq-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        // Outside xcodebuild runs must not make the job wait
        try Data(#"{"watch": ["no-such-process"]}"#.utf8).write(to: home.appendingPathComponent("config.json"))

        for args in [["run", "--help"], ["run", "-h"], ["run", "--label", "x", "--help"]] {
            let r = try Self.xq(args, home: home)
            #expect(r.status == 0, "\(args)")
            #expect(r.out.contains("USAGE: xq run [options] -- <command>"), "\(args): \(r.out)")
        }
        for args in [["run", "--lable", "x", "--", "/bin/echo"], ["run", "--label", "x"], ["run", "--"]] {
            let r = try Self.xq(args, home: home)
            #expect(r.status == 64, "\(args)")
            #expect(r.err.contains("xq run [options] -- <command>"), "\(args): \(r.err)")
        }

        // After -- an option goes to the command. It is the first job, so nothing above was queued
        let r = try Self.xq(["run", "--", "/bin/echo", "--help"], home: home)
        #expect(r.status == 0)
        #expect(r.out == "--help\n")
        #expect(r.err.contains("#1 "), "\(r.err)")
    }
}
