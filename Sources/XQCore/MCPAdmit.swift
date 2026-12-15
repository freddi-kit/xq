import Foundation
import MCP

/// The MCP tool wait_for_admit: under the agent policy, waits until something of this agent's waits for an admit,
/// until something ends while it does, or until something of this agent's starts, ends or leaves (AdmitWaits.wait,
/// shared with xq wait --admit). It reports facts; the agent decides whether to admit, hold or wait again
extension XQMCP {
    static let waitForAdmitTool = Tool(name: "wait_for_admit", description: """
        Under the agent policy: wait until something of yours waits for an admit (a job or turn at the head of the \
        queue, or the boot of a simulator for a loan), until something of yours that the cursor saw waiting for one \
        no longer does (it started, was admitted or held, left, or its loan began), until, while something of yours \
        waits for one, a running job or turn ends or a simulator is given back, until something of yours that the \
        cursor knew (a job, a turn, a simulator wait) starts, is lent its simulator, ends or leaves the queue \
        (admitted by anyone or by a rule in policyOptions.autoAdmit, seen waiting or not; the change says which, \
        as in "admitted (rule: <name>)"), or until `wait` seconds pass. If ps or simctl gives no answer \
        (a very busy Mac), the answer says so with late: true, and still tells what of yours started, ended or left. The answer lists what waits for \
        an admit (number, label, kind, how long), what else of yours waits and why, and what changed, plus a cursor. \
        xq does not judge whether to admit: read explain (job: <number>) and status for the figures, then admit, \
        hold, or leave it (xq admits by itself only what a rule someone wrote in policyOptions.autoAdmit matches) and call wait_for_admit again with the cursor, so the same picture is not answered again. \
        Without a cursor, it answers at once if something already waits. Yours are the jobs, turns, loans and \
        simulator waits started under your agent's process (xq run and xq sim take from your shells, and take and \
        sim_take here); subagents that share the process are not told apart. `all` covers everyone's. A long `wait` \
        is fine: some agents move an MCP call that runs for minutes to the background and hand over the result \
        when it ends. Under another policy, it answers at once that nothing waits for an admit.
        """,
        inputSchema: schema([
            "wait": ["type": "integer", "description": "The most seconds to wait in this call (0 to 600). Default 60."],
            "cursor": ["type": "string", "description": "The cursor from the last answer of wait_for_admit."],
            "all": ["type": "boolean", "description": "Everyone's items, not only yours. Default false."],
        ]), annotations: readOnly)

    static func waitForAdmit(_ a: Arguments) async throws -> Answer {
        let wait = min(max(a.int("wait") ?? 60, 0), 600)
        var cursor: AdmitWaits.Cursor?
        if let text = a.string("cursor") {
            guard let c = AdmitWaits.Cursor(text) else {
                throw ToolError("the cursor \(text) is not one wait_for_admit returned (leave it out to start over)")
            }
            cursor = c
        }
        let scope: AdmitWaits.Scope = a.bool("all") == true ? .everyone : .caller(of: getpid())
        let answer = await AdmitWaits.wait(scope: scope, cursor: cursor, until: Date().addingTimeInterval(Double(wait)))
        return admitAnswer(answer)
    }

    /// The text and JSON of a wait_for_admit answer
    static func admitAnswer(_ answer: AdmitWaits.Answer) -> Answer {
        var lines = answer.lines
        if answer.reason != .policy {
            let first = answer.waits.first(where: { $0.kind != .boot }).map { " (job: \($0.id))" } ?? ""
            lines.append("For the figures, read explain\(first) and status. To wait for the next change, call "
                         + "wait_for_admit with cursor: \"\(answer.cursor.text)\".")
        }
        return Answer(text: lines.joined(separator: "\n"), json: answer.json)
    }
}
