import ArgumentParser
import Foundation
import XQCore

struct MCPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve the queue to a coding agent over MCP (stdio).",
        discussion: """
            Add it to Claude Code with: claude mcp add xq -- xq mcp

            The agent can see the queue (status, explain, history), steer it (admit, hold, release, front, cancel), \
            borrow simulators (sim_list, sim_take, sim_give) and switch policies and config files for everyone. \
            stdout carries only MCP messages; xq logs what it does to the unified log (xq log --category mcp).
            """)

    func run() async throws {
        do {
            try await XQMCP.serveStdio(version: XQ.configuration.version)
        } catch {
            fail("the MCP server stopped: \(error)")
        }
    }
}
