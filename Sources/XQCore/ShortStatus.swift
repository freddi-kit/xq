import Foundation

/// xq status --short and the MCP tool status with `short: true`: the machine on one line, then one line per running
/// job or turn, waiting job or turn, wait to borrow a simulator, simulator loan of its own and program running outside
/// xq. Number, state, how long, label, then the simulators and why it waits; never the command. Made from a
/// StatusReport, so it says what the JSON says
public enum ShortStatus {
    /// The longest label that keeps the columns lined up; a longer one pushes its line to the right (it is not cut)
    static let labelColumn = 32

    /// The lines. width: cut each line to this many columns (a terminal); nil: never cut (a pipe, an agent)
    public static func text(_ r: StatusReport, width: Int? = nil) -> String {
        var lines = [machineLine(r)]
        let rows = rows(r)
        if rows.isEmpty {
            lines.append("Nothing runs, waits or is lent.")
        } else {
            lines += table(rows)
        }
        guard let width else { return lines.joined(separator: "\n") }
        return lines.map { cut($0, to: width) }.joined(separator: "\n")
    }

    /// "Machine: CPU 6.6/10 cores in use, 9.4 avg over 1 min; 12.3/32 GB free; memory normal; thermal normal; room
    /// for one more". Built from the fields, not from machine.text
    static func machineLine(_ r: StatusReport) -> String {
        let m = r.machine
        var cpu: String
        if let busy = m.busyCores {
            cpu = String(format: "CPU %.1f/%d cores in use", busy, m.cores)
            if let avg = m.busyCoresAvg, m.cpuSamples > 1 { cpu += String(format: ", %.1f avg over 1 min", avg) }
            if m.cpuNearFull { cpu += ", near full" }
        } else {
            cpu = "CPU unknown" + (r.late.contains("cpu") ? " (took too long)" : "")
        }
        var parts = [cpu, String(format: "%.1f/%.0f GB free", m.availableGB, m.totalGB), "memory \(m.memoryPressure)",
                     "thermal \(m.thermal)", r.room.fits ? "room for one more" : "no room for one more"]
        let late = r.late.filter { $0 != "cpu" }
        if !late.isEmpty { parts.append("no answer in time: " + late.joined(separator: ", ")) }
        return "Machine: " + parts.joined(separator: "; ")
    }

    struct Row: Equatable {
        var number: String
        var state: String
        var time: String
        var label: String
        var detail: String
    }

    static func rows(_ r: StatusReport) -> [Row] {
        let names = simulatorNames(r)
        let name = { (udid: String) in names[udid] ?? String(udid.prefix(8)) }
        let admits = Set((r.waitingForAdmit ?? []).map(\.id))
        let admit = "waits for an admit"

        /// The simulators of a job: its own (--sim), then the loans it uses
        func sims(_ j: StatusReport.JobInfo) -> [String] {
            let loans = j.loans ?? []
            let lent = Set(loans.map(\.udid))
            let own = j.allSimulators == true ? ["all simulators"] : j.simulators.filter { !lent.contains($0) }.map(name)
            return own + loans.map { l in l.name + (l.id.map { " (loan #\($0))" } ?? "") }
        }

        var rows: [Row] = []
        for j in r.running {
            let detail = (j.take == true ? ["turn"] : []) + sims(j)
            rows.append(Row(number: "#\(j.id)", state: "running", time: Format.duration(j.runningSeconds ?? 0), label: j.label,
                            detail: detail.joined(separator: ", ")))
        }
        let head = r.waiting.first?.job.id
        for w in r.waiting {
            let j = w.job
            let why: String? = if admits.contains(j.id) {
                admit
            } else if let d = j.decision, d.kind == "hold" {
                d.text
            } else if let b = w.blocker {
                b.kind == "ahead" ? head.map { "behind #\($0)" } : b.text
            } else {
                "starts at its next check"
            }
            let detail = (j.take == true ? ["turn"] : []) + sims(j) + (why.map { [$0] } ?? [])
            rows.append(Row(number: "#\(j.id)", state: "waiting", time: Format.duration(j.waitedSeconds), label: j.label,
                            detail: detail.joined(separator: ", ")))
        }
        for w in r.simulatorWaits {
            var detail = "for \(w.simulator.name)" + (w.position > 1 ? " (place \(w.position))" : "")
            if admits.contains(w.id) { detail += ", " + admit } else if let b = w.blocker { detail += ", " + b.text }
            rows.append(Row(number: "#\(w.id)", state: "waiting", time: Format.duration(w.waitedSeconds), label: w.label,
                            detail: detail))
        }
        for l in r.loans {
            var detail = l.simulator.name
            if let left = l.endsInSeconds { detail += ", ends in \(Format.duration(left))" }
            if let id = l.id { detail += l.agent == true ? ", give with sim_give \(id)" : ", give with xq sim give \(id)" }
            rows.append(Row(number: l.id.map { "#\($0)" } ?? "-", state: "lent", time: Format.duration(l.seconds), label: l.label,
                            detail: detail))
        }
        for p in r.outside {
            rows.append(Row(number: "-", state: "outside", time: Format.duration(p.seconds), label: p.name, detail: "pid \(p.pid)"))
        }
        return rows
    }

    /// Simulator names by UDID, from everything in the report that names one
    static func simulatorNames(_ r: StatusReport) -> [String: String] {
        var names: [String: String] = [:]
        for s in r.simulators ?? [] { names[s.udid] = s.name }
        for w in r.simulatorWaits { names[w.simulator.udid] = w.simulator.name }
        for l in r.loans { names[l.simulator.udid] = l.simulator.name }
        for j in r.running + r.waiting.map(\.job) { for l in j.loans ?? [] { names[l.udid] = l.name } }
        return names
    }

    /// The rows in columns: numbers and states padded, times to the right, labels padded up to labelColumn
    static func table(_ rows: [Row]) -> [String] {
        let widest = { (cell: (Row) -> String) in rows.map { width(cell($0)) }.max() ?? 0 }
        let number = widest(\.number), state = widest(\.state), time = widest(\.time)
        let label = min(labelColumn, widest(\.label))
        return rows.map { row in
            let cells = [pad(row.number, number), pad(row.state, state), String(repeating: " ", count: time - width(row.time)) + row.time,
                         row.detail.isEmpty ? row.label : pad(row.label, label), row.detail]
            return cells.joined(separator: "  ").replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
    }

    static func pad(_ s: String, _ to: Int) -> String { s + String(repeating: " ", count: max(0, to - width(s))) }

    /// Columns a string takes in a terminal: two for wide characters (CJK, emoji), none for combining marks
    public static func width(_ s: String) -> Int { s.unicodeScalars.reduce(0) { $0 + width($1) } }

    static func width(_ c: Unicode.Scalar) -> Int {
        switch c.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return 0
        default: break
        }
        switch c.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
             0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1F64F,
             0x1F900...0x1F9FF, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }

    /// The line cut to width columns, without a mark (the cut part is the end of the detail)
    public static func cut(_ line: String, to columns: Int) -> String {
        guard columns > 0, width(line) > columns else { return line }
        var out = ""
        var used = 0
        for ch in line {
            let w = width(String(ch))
            if used + w > columns { break }
            out.append(ch)
            used += w
        }
        return out.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
    }
}
