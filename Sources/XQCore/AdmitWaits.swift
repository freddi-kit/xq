import Foundation
import os

/// Under the agent policy: what waits for an admit, and a call that waits until that changes for a caller (the MCP
/// tool wait_for_admit, xq wait --admit).
///
/// xq only reports facts here: what waits for an admit, for how long, and what changed. Whether and when to admit is
/// the agent's (or the person's) decision; explain and status give the figures. Nothing here asks the built-in rule.
///
/// Everything is worked out from the state file and the process tree when it is read, so nothing new is stored: an
/// older xq that rewrites the state loses nothing of this
public enum AdmitWaits {
    // MARK: What waits for an admit

    /// One thing that waits for an admit, and nothing else: the job or turn at the head of the queue whose blocker is
    /// the admit (Scheduler.Blocker.awaitingAgent), or a wait to borrow a simulator whose boot waits for one. Jobs
    /// behind the head wait for the queue, not for an admit
    public struct Item: Equatable, Sendable {
        public enum Kind: String, Sendable { case job, turn, boot }

        public var id: Int
        public var kind: Kind
        public var label: String
        /// A job's or a turn's project (nil for a boot)
        public var project: String?
        /// The simulator a boot is for (nil for a job or a turn)
        public var simulator: String?
        /// Since when it waits for an admit (agentWaitSince, noted by its waiter; or when this was read)
        public var since: Date
        /// Seconds until the built-in rule decides instead (agentTimeoutSeconds), if set
        public var left: Int?
        /// The process that waits for it (xq run, xq take, xq sim take, or an MCP server): tells whose it is
        public var waiter: Int32

        public init(id: Int, kind: Kind, label: String, project: String? = nil, simulator: String? = nil, since: Date,
                    left: Int? = nil, waiter: Int32) {
            self.id = id
            self.kind = kind
            self.label = label
            self.project = project
            self.simulator = simulator
            self.since = since
            self.left = left
            self.waiter = waiter
        }

        /// "#31 MyApp sample build (2 min)", "#12 MyApp in Xcode (turn, 1 min)", "#33 iPhone 17e boot for MyApp
        /// screenshots (40 sec)"
        public func text(now: Date = Date()) -> String {
            let what = kind == .boot ? "\(simulator ?? "simulator") boot for \(label)" : label
            let parts = (kind == .turn ? ["turn"] : []) + [Format.since(since, now: now)]
                + (left.map { ["the built-in rule decides in \(Format.duration($0))"] } ?? [])
            return "#\(id) \(what) (\(parts.joined(separator: ", ")))"
        }

        public func json(now: Date = Date()) -> [String: Any] {
            var o: [String: Any] = ["id": id, "kind": kind.rawValue, "label": label, "since": since.formatted(.iso8601),
                                    "seconds": max(0, Int(now.timeIntervalSince(since))), "text": text(now: now)]
            if let project { o["project"] = project }
            if let simulator { o["simulator"] = simulator }
            if let left { o["builtinRuleInSeconds"] = left }
            return o
        }
    }

    /// What waits for an admit, in number order: the head of the queue if its blocker is the admit, and each wait for a
    /// simulator whose boot waits for one (simSteps: Lending.blocker by number, as Snapshot.simWaitSteps)
    public static func items(state s: State, headBlocker: Scheduler.Blocker?, simSteps: [Int: Lending.Step],
                             now: Date = Date()) -> [Item] {
        var out: [Item] = []
        if let head = s.waiting.first, case .awaitingAgent(_, let left)? = headBlocker {
            out.append(Item(id: head.id, kind: head.isTake ? .turn : .job, label: head.label, project: head.project,
                            since: head.agentWaitSince ?? now, left: left, waiter: head.wrapperPid))
        }
        for w in s.simWaits {
            guard case .room(.awaitingAgent(_, let left))? = simSteps[w.id] else { continue }
            out.append(Item(id: w.id, kind: .boot, label: w.label, simulator: w.name, since: w.agentWaitSince ?? now,
                            left: left, waiter: w.waiter))
        }
        return out.sorted { $0.id < $1.id }
    }

    /// "Waiting for an admit: #31 MyApp sample build (2 min), ..." for xq status and the MCP tool status; nil under
    /// another policy, where nothing waits for an admit
    public static func line(_ snap: Snapshot, now: Date = Date()) -> String? {
        guard Policy.byAgent(snap.config) else { return nil }
        let items = snap.admitWaits
        // Without the simulators listed, whether a boot waits for an admit is not known
        let unchecked = snap.sims.isEmpty && !snap.state.simWaits.isEmpty ? " (simulator boots not checked)" : ""
        return "Waiting for an admit: " + (items.isEmpty ? "none" : items.map { $0.text(now: now) }.joined(separator: ", ")) + unchecked
    }

    /// For a waiting xq run, xq take or xq sim take: repeats its admit line every few minutes while it waits for an
    /// admit (the first line comes from the change of what it waits for), with how long it has waited and how to admit it
    public struct Reminder: Sendable {
        /// Every 3 minutes. Debug builds read XQ_REMINDER_SECONDS instead, for tests (see CONTRIBUTING.md)
        public static var every: TimeInterval {
            #if DEBUG
            if let s = ProcessInfo.processInfo.environment["XQ_REMINDER_SECONDS"].flatMap(Double.init), s > 0 { return s }
            #endif
            return 180
        }

        var since: Date?
        var last: Date?

        public init() {}

        /// At each look: whether it waits for an admit now. Returns the line to say when one is due
        public mutating func look(waits: Bool, id: Int, label: String, now: Date = Date()) -> String? {
            guard waits else {
                (since, last) = (nil, nil)
                return nil
            }
            guard let since, let last else {
                (self.since, self.last) = (now, now)
                return nil
            }
            guard now.timeIntervalSince(last) >= Self.every else { return nil }
            self.last = now
            return "#\(id) \(label): still waits for an admit (for \(Format.since(since, now: now))): xq admit \(id), "
                + "or the MCP tool admit"
        }
    }

    // MARK: Whose

    /// The process tree, from the kernel (sysctl, no ps). Tests pass their own
    public struct Lineage: Sendable {
        public var parent: @Sendable (Int32) -> Int32?
        public var name: @Sendable (Int32) -> String?

        public init(parent: @escaping @Sendable (Int32) -> Int32?, name: @escaping @Sendable (Int32) -> String?) {
            self.parent = parent
            self.name = name
        }

        public static let kernel = Lineage(parent: { ProcTable.parentPid(of: $0) }, name: { ProcTable.kernelName(of: $0) })

        /// pid and the processes above it, up to (not including) launchd
        public func ancestors(of pid: Int32) -> [Int32] {
            var out: [Int32] = [pid]
            var p = pid
            while let q = parent(p), q > 1, !out.contains(q) {
                out.append(q)
                p = q
            }
            return out
        }
    }

    /// Programs that only pass a command on: a shell, nice, env. Whose an item is goes by the first process above them
    static let passers: Set<String> = ["zsh", "bash", "sh", "dash", "ksh", "tcsh", "csh", "fish", "nice", "env", "nohup",
                                       "time", "timeout", "caffeinate"]

    /// Whose items count as the caller's
    public struct Scope: Equatable, Sendable {
        /// The caller: the items whose waiter runs under this process. nil: everyone's
        public var anchor: Int32?

        public init(anchor: Int32?) { self.anchor = anchor }

        public static let everyone = Scope(anchor: nil)

        /// The caller of pid (an xq wait, or an MCP server): the first process above pid that is not a shell (nor nice,
        /// env and the like). For a command an agent runs, or for an agent's MCP server, that is the agent's process,
        /// which also started the agent's other shells; for a person, the terminal's login (one tab) or tmux
        public static func caller(of pid: Int32 = getpid(), lineage: Lineage = .kernel) -> Scope {
            var p = pid
            while let q = lineage.parent(p), q > 1 {
                if !passers.contains(lineage.name(q) ?? "") { return Scope(anchor: q) }
                p = q
            }
            return Scope(anchor: p == pid ? pid : p)
        }

        public enum Whose: Equatable, Sendable {
            case mine, others
            /// Its waiter was left without the process that started it (the shell exited and it was handed to
            /// launchd), so whose it is cannot be told
            case unknown
        }

        /// Whose the item waited for by waiter is
        public func whose(_ waiter: Int32, lineage: Lineage) -> Whose {
            guard let anchor else { return .mine }
            let up = lineage.ancestors(of: waiter)
            if up.contains(anchor) { return .mine }
            // Nothing above it but shells up to launchd: orphaned. (A service started by a shell script that runs a
            // program, such as a CI runner, has a program above it, and is someone else's)
            if let top = up.last, lineage.parent(top) == 1, up.dropFirst().allSatisfy({ passers.contains(lineage.name($0) ?? "") }) {
                return .unknown
            }
            return .others
        }
    }

    // MARK: Waiting for a change

    /// Where the last answer left off, passed to the next call so that an unchanged picture is not answered again.
    /// Worked out from the state when it was read, so it works across xq processes and needs nothing stored:
    /// - time: when it was read;
    /// - seen: the numbers that waited for an admit then;
    /// - lastDone: the number of the last finished job in the history then (0: none). The history is kept in the order
    ///   jobs ended, so what comes after it ended since. The state keeps times in whole seconds, so times alone would
    ///   miss what ended in the same second as the read;
    /// - returned: the latest time a simulator was given back then (State.simReturned), and the simulators given back
    ///   at that very time (the first 8 characters of their UDIDs);
    /// - mine: the caller's jobs, turns and simulator waits in the queue then (everyone's with all), and whether each
    ///   ran or waited. What became of them is answered whether or not they were seen waiting for an admit: one admitted
    ///   (from the menu, say) before any look saw it wait, or while ps gave no answer, still starts and ends.
    /// Without lastDone or returned (a cursor made in the tests), the time decides instead; without mine (a cursor of an
    /// older xq), what became of the caller's items is answered from the next cursor on.
    /// Text: "<seconds since 1970>;<numbers>;<lastDone>;<returned seconds>;<UDID prefixes>;<mine>", mine as "1r,2w"
    public struct Cursor: Equatable, Sendable {
        /// Whether one of the caller's items ran or waited
        public enum Mark: String, Sendable { case waiting = "w", running = "r" }

        public var time: Date
        public var seen: Set<Int>
        public var lastDone: Int?
        public var returned: (at: Date, udids: Set<String>)?
        public var mine: [Int: Mark]?

        public init(time: Date, seen: Set<Int> = [], lastDone: Int? = nil, returned: (at: Date, udids: Set<String>)? = nil,
                    mine: [Int: Mark]? = nil) {
            self.time = time
            self.seen = seen
            self.lastDone = lastDone
            self.returned = returned
            self.mine = mine
        }

        /// Where state s is now, read at time
        public init(state s: State, time: Date, seen: Set<Int>, mine: [Int: Mark]? = nil) {
            let latest = s.simReturned.values.max()
            let udids = latest.map { at in Set(s.simReturned.filter { $0.value == at }.keys.map { String($0.prefix(8)) }) } ?? []
            self.init(time: time, seen: seen, lastDone: s.history.last?.id ?? 0,
                      returned: (latest ?? Date(timeIntervalSince1970: 0), udids), mine: mine)
        }

        public static func == (a: Cursor, b: Cursor) -> Bool {
            a.time == b.time && a.seen == b.seen && a.lastDone == b.lastDone && a.returned?.at == b.returned?.at
                && a.returned?.udids == b.returned?.udids && a.mine == b.mine
        }

        public init?(_ text: String) {
            let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ";", omittingEmptySubsequences: false)
            guard [2, 5, 6].contains(parts.count), let t = Double(parts[0]) else { return nil }
            var seen: Set<Int> = []
            for n in parts[1].split(separator: ",") {
                guard let i = Int(n.trimmingCharacters(in: CharacterSet(charactersIn: "# "))) else { return nil }
                seen.insert(i)
            }
            self.init(time: Date(timeIntervalSince1970: t), seen: seen)
            guard parts.count >= 5 else { return }
            guard let done = Int(parts[2]), let at = Double(parts[3]) else { return nil }
            lastDone = done
            returned = (Date(timeIntervalSince1970: at), Set(parts[4].split(separator: ",").map(String.init)))
            guard parts.count == 6 else { return }
            var mine: [Int: Mark] = [:]
            for e in parts[5].split(separator: ",") {
                guard let m = e.last.flatMap({ Mark(rawValue: String($0)) }), let i = Int(e.dropLast()) else { return nil }
                mine[i] = m
            }
            self.mine = mine
        }

        public var text: String {
            var t = String(format: "%.3f", time.timeIntervalSince1970) + ";" + seen.sorted().map(String.init).joined(separator: ",")
            if let lastDone, let returned {
                t += ";\(lastDone);\(Int(returned.at.timeIntervalSince1970));" + returned.udids.sorted().joined(separator: ",")
                if let mine { t += ";" + mine.sorted { $0.key < $1.key }.map { "\($0.key)\($0.value.rawValue)" }.joined(separator: ",") }
            }
            return t
        }

        /// The finished jobs in s that ended after this cursor
        func ended(in s: State) -> [Done] {
            if let lastDone {
                if lastDone == 0 { return s.history }
                if let i = s.history.lastIndex(where: { $0.id == lastDone }) { return Array(s.history[(i + 1)...]) }
            }
            // Unknown, or no longer in the history (it keeps the last 50): by time
            return s.history.filter { $0.ended > time }
        }

        /// The simulators in s given back after this cursor (UDID, when)
        func returns(in s: State) -> [(udid: String, at: Date)] {
            s.simReturned.filter { udid, at in
                guard let returned else { return at > time }
                return at > returned.at || (at == returned.at && !returned.udids.contains(String(udid.prefix(8))))
            }
            .map { ($0.key, $0.value) }.sorted { ($0.at, $0.udid) < ($1.at, $1.udid) }
        }
    }

    /// Why a call returned
    public enum Reason: String, Sendable {
        /// Something of the caller's (or with all, anyone's) waits for an admit that did not before
        case waits
        /// While something waits for an admit, a running job or turn ended, or a simulator was given back; or something
        /// of the caller's (anyone's with all) in the cursor's mine started, was lent its simulator, ended or left
        case changed
        /// Nothing of the above before the deadline
        case deadline
        /// The policy is not agent: nothing waits for an admit under it
        case policy
    }

    /// Something that changed since the cursor
    public struct Change: Equatable, Sendable {
        /// ended (a job or turn that ran), returned (a simulator), noLonger (an item no longer waits for an admit),
        /// started (one of the caller's jobs or turns), lent (one of the caller's simulator waits got its simulator),
        /// left (one of the caller's items left the queue without running)
        public var kind: String
        public var id: Int?
        public var text: String
    }

    /// What the queue looked like at one read, as far as admits go
    public struct Picture: Sendable {
        public var state: State
        public var config: Config
        public var headBlocker: Scheduler.Blocker?
        public var simSteps: [Int: Lending.Step]
        /// The simulators, if they were listed (names and whether they are booted)
        public var sims: [Sim]
        public var taken: Date

        public init(state: State, config: Config, headBlocker: Scheduler.Blocker?, simSteps: [Int: Lending.Step],
                    sims: [Sim], taken: Date) {
            self.state = state
            self.config = config
            self.headBlocker = headBlocker
            self.simSteps = simSteps
            self.sims = sims
            self.taken = taken
        }
    }

    /// The answer of one look, or of a whole call
    public struct Answer: Sendable {
        /// nil: nothing to answer yet (keep waiting)
        public var reason: Reason?
        public var policy: String
        public var all: Bool
        /// The caller's items (everyone's with all) that wait for an admit now
        public var waits: [Item]
        /// Items that wait for an admit whose owner cannot be told (Scope.Whose.unknown); empty with all
        public var unknown: [Item]
        /// The caller's items that wait for something else: number, label, why
        public var others: [(id: Int, label: String, why: String)]
        public var changes: [Change]
        /// What to pass to the next call
        public var cursor: Cursor
        public var taken: Date
        /// ps or simctl gave no answer in time: what waits for an admit is not known (waits, unknown and others are
        /// empty). changes then holds only what the state file tells without them (what started, ended, left or was
        /// given back); with none, the cursor is the one the call was given
        public var late = false

        /// Lines for people and agents (without how to call again: each entry says that its own way)
        public var lines: [String] {
            var out: [String] = []
            let whose = all ? "" : "yours, "
            switch reason {
            case .waits?: out.append("Something new waits for an admit.")
            case .changed?:
                out.append(changes.contains { $0.kind == "noLonger" } ? "Something stopped waiting for an admit."
                           : changes.contains { Self.own.contains($0.kind) } || ownEnded
                           ? (all ? "Something started, ended or left." : "Something of yours started, ended or left.")
                           : "Something ended while something waits for an admit.")
            case .deadline?: out.append("Nothing changed before the deadline.")
            case .policy?:
                out.append("The policy is \(policy), not agent: nothing waits for an admit under it (the policy decides when jobs start).")
                return out
            case nil: break
            }
            if late {
                out.append("Not known what waits for an admit: ps or simctl gave no answer before the deadline.")
                if !changes.isEmpty { out.append("Changed: " + changes.map(\.text).joined(separator: "; ")) }
                return out
            }
            out.append("Waiting for an admit (\(whose)\(waits.count)): "
                       + (waits.isEmpty ? "none" : waits.map { $0.text(now: taken) }.joined(separator: ", ")))
            if !unknown.isEmpty {
                out.append("Waiting for an admit, owner unknown (its shell has exited): "
                           + unknown.map { $0.text(now: taken) }.joined(separator: ", "))
            }
            if !others.isEmpty {
                out.append("Waiting for something else (\(whose)\(others.count)): "
                           + others.map { "#\($0.id) \($0.label): \($0.why)" }.joined(separator: "; "))
            }
            if !changes.isEmpty { out.append("Changed: " + changes.map(\.text).joined(separator: "; ")) }
            return out
        }

        /// Kinds of change that only the caller's items make
        static let own: Set<String> = ["started", "lent", "left"]
        /// One of the caller's items in the cursor's mine ended (its change is the kind ended, as anyone's)
        var ownEnded = false

        public var json: [String: Any] {
            [
                "reason": reason?.rawValue as Any? ?? NSNull(),
                "policy": policy,
                "all": all,
                "waitingForAdmit": waits.map { $0.json(now: taken) },
                "ownerUnknown": unknown.map { $0.json(now: taken) },
                "waitingForOther": others.map { ["id": $0.id, "label": $0.label, "why": $0.why] as [String: Any] },
                "changes": changes.map { c -> [String: Any] in
                    var o: [String: Any] = ["kind": c.kind, "text": c.text]
                    if let id = c.id { o["id"] = id }
                    return o
                },
                "cursor": cursor.text,
                "late": late,
            ]
        }
    }

    /// One look at a picture for a caller (pure, for the tests). Returns with a reason when, since the cursor,
    /// something in scope started waiting for an admit (a number not in cursor.seen), something in cursor.seen no
    /// longer waits for one (it started, was admitted or held, left, or its loan began), or, while something in scope
    /// waits for an admit, a job or turn that ran ended or a simulator was given back; with .deadline when
    /// deadlinePassed; without a reason otherwise. Never because of room on the Mac
    public static func look(_ p: Picture, scope: Scope, lineage: Lineage, cursor: Cursor, deadlinePassed: Bool) -> Answer {
        let policy = Policy.name(p.config)
        let all = scope.anchor == nil
        guard Policy.byAgent(p.config) else {
            return Answer(reason: .policy, policy: policy, all: all, waits: [], unknown: [], others: [], changes: [],
                          cursor: Cursor(state: p.state, time: p.taken, seen: []), taken: p.taken)
        }
        let st = p.state
        // A waiter that has exited leaves its item behind until the next tidy: it is nobody's
        let alive = { (pid: Int32) in lineage.parent(pid) != nil }
        let found = items(state: st, headBlocker: p.headBlocker, simSteps: p.simSteps, now: p.taken).filter { alive($0.waiter) }
        var waits: [Item] = [], unknown: [Item] = []
        for i in found {
            switch scope.whose(i.waiter, lineage: lineage) {
            case .mine: waits.append(i)
            case .unknown: unknown.append(i)
            case .others: break
            }
        }
        let now = Set((waits + unknown).map(\.id))
        // The caller's other waiting items, with what they wait for
        var others: [(id: Int, label: String, why: String)] = []
        let head = st.waiting.first
        for j in st.waiting where !now.contains(j.id) && alive(j.wrapperPid) && scope.whose(j.wrapperPid, lineage: lineage) == .mine {
            let why = j.id == head?.id ? (p.headBlocker?.text ?? "starts at its next check")
                : Scheduler.Blocker.ahead(head ?? j).text
            others.append((j.id, j.label, why))
        }
        for w in st.simWaits.sorted(by: { $0.id < $1.id }) where !now.contains(w.id) && alive(w.waiter)
            && scope.whose(w.waiter, lineage: lineage) == .mine {
            let why = switch p.simSteps[w.id] {
            case .waiting(let why)?: "\(w.name): \(why)"
            case .room(let b)?: "booting \(w.name) waits for room: \(b.text)"
            default: p.sims.isEmpty ? "\(w.name) (not checked)" : "\(w.name) is lent at its next check"
            }
            others.append((w.id, w.label, why))
        }
        // What changed since the cursor: jobs and turns that ran and ended, simulators given back, and items that
        // no longer wait for an admit
        var changes: [Change] = []
        for d in cursor.ended(in: st) where d.started != nil {
            let took = d.started.map { " after " + Format.duration(Int(d.ended.timeIntervalSince($0))) } ?? ""
            changes.append(Change(kind: "ended", id: d.id, text: "#\(d.id) \(d.label) (\(d.project)) ended: \(Format.status(d.status))\(took)"))
        }
        for (udid, _) in cursor.returns(in: st) {
            let sim = p.sims.first { $0.udid == udid }
            let name = (sim?.name ?? "simulator") + " \(udid.prefix(8))"
            changes.append(Change(kind: "returned", id: nil, text: "\(name) was given back" + (sim?.booted == false ? ", now shut down" : "")))
        }
        for id in cursor.seen.subtracting(now).sorted() {
            changes.append(Change(kind: "noLonger", id: id, text: "#\(id) no longer waits for an admit: " + after(id, in: p)))
        }
        let ended = changes.contains { $0.kind != "noLonger" }
        let stopped = changes.contains { $0.kind == "noLonger" }
        let current = mine(st, scope: scope, lineage: lineage)
        let (own, ownEnded) = ownChanges(st, mine: current, cursor: cursor, answered: Set(changes.compactMap(\.id)))
        changes += own
        let reason: Reason? = !now.subtracting(cursor.seen).isEmpty ? .waits
            : (stopped || !own.isEmpty || ownEnded || (!now.isEmpty && ended)) ? .changed
            : deadlinePassed ? .deadline : nil
        var a = Answer(reason: reason, policy: policy, all: all, waits: waits, unknown: unknown, others: others,
                       changes: changes, cursor: Cursor(state: st, time: p.taken, seen: now, mine: current), taken: p.taken)
        a.ownEnded = ownEnded
        return a
    }

    /// The caller's jobs, turns and simulator waits in the queue (everyone's with all), and whether each runs. Only
    /// the state file and the kernel's process tree: no ps
    static func mine(_ st: State, scope: Scope, lineage: Lineage) -> [Int: Cursor.Mark] {
        let ours = { (pid: Int32) in lineage.parent(pid) != nil && scope.whose(pid, lineage: lineage) == .mine }
        var out: [Int: Cursor.Mark] = [:]
        for j in st.jobs where ours(j.wrapperPid) { out[j.id] = j.phase == .running ? .running : .waiting }
        for w in st.simWaits where ours(w.waiter) { out[w.id] = .waiting }
        return out
    }

    /// What became of the items in cursor.mine, now that the caller's items are current: started, lent, left, and
    /// whether one of them ended (that change is already in the list of what ended). answered: numbers that already
    /// have a change (an item that no longer waits for an admit says what became of it)
    static func ownChanges(_ st: State, mine current: [Int: Cursor.Mark], cursor: Cursor,
                           answered: Set<Int>) -> (changes: [Change], ended: Bool) {
        guard let before = cursor.mine else { return ([], false) }
        let endedIds = Set(cursor.ended(in: st).filter { $0.started != nil }.map(\.id))
        var out: [Change] = []
        var ended = false
        for (id, was) in before.sorted(by: { $0.key < $1.key }) {
            if let now = current[id] {
                guard was == .waiting, now == .running, !answered.contains(id),
                      let j = st.jobs.first(where: { $0.id == id }) else { continue }
                let how = j.decision.map { " (\($0.text))" } ?? ""
                out.append(Change(kind: "started", id: id, text: "#\(id) \(j.label) started\(how)"))
                continue
            }
            // Still in the queue but no longer counted as the caller's (its waiter has exited): tidy removes it
            if st.jobs.contains(where: { $0.id == id }) || st.simWaits.contains(where: { $0.id == id }) { continue }
            if endedIds.contains(id) {
                ended = true
                continue
            }
            if answered.contains(id) { continue }
            if was == .waiting, let l = st.leases.first(where: { $0.id == id }) {
                let how = l.decision.map { " (\($0.text))" } ?? ""
                out.append(Change(kind: "lent", id: id, text: "#\(id) \(l.label): \(l.name) is lent to it\(how)"))
                continue
            }
            if let d = st.history.last(where: { $0.id == id }) {
                if d.started != nil { continue }  // it ended before the cursor's last finished job: told then
                out.append(Change(kind: "left", id: id, text: "#\(id) \(d.label) left the queue: \(Format.status(d.status))"))
                continue
            }
            out.append(Change(kind: "left", id: id, text: "#\(id) left the queue"))
        }
        return (out, ended)
    }

    /// What became of number id, which waited for an admit
    static func after(_ id: Int, in p: Picture) -> String {
        let st = p.state
        if let j = st.jobs.first(where: { $0.id == id }) {
            if j.phase == .running { return "running" + (j.decision.map { " (\($0.text))" } ?? "") }
            if let d = j.decision { return d.text }
            if st.waiting.first?.id != id { return "it waits for the queue" }
            return p.headBlocker.map { "it waits: \($0.text)" } ?? "it starts at its next check"
        }
        if let w = st.simWaits.first(where: { $0.id == id }) {
            if let d = w.decision { return d.text }
            return "it waits for \(w.name)"
        }
        if let l = st.leases.first(where: { $0.id == id }) { return "\(l.name) is lent to it" + (l.decision.map { " (\($0.text))" } ?? "") }
        if let d = st.history.last(where: { $0.id == id }) { return d.started == nil ? "it left the queue" : "it ended" }
        return "it is gone"
    }

    // MARK: The call

    /// Reads the queue with fresh facts: the head's blocker and each simulator wait's step. ps runs only when
    /// something waits, and simctl only when someone waits for a simulator.
    /// within: a time limit for ps and simctl (nil: none); nil when they gave no answer within it. They go through
    /// Probes.current, so debug builds can make them stuck (XQ_FAKE_STUCK)
    public static func picture(state st: State, config cfg: Config, within limit: Duration? = nil) async -> Picture? {
        let now = Date()
        guard Policy.byAgent(cfg), !st.waiting.isEmpty || !st.simWaits.isEmpty else {
            return Picture(state: st, config: cfg, headBlocker: nil, simSteps: [:], sims: [], taken: now)
        }
        let probes = Probes.current
        let listSims = !st.simWaits.isEmpty
        guard let facts = await TimeLimit.run(limit, { (await probes.processes(), listSims ? await probes.simulators() : []) })
        else { return nil }
        let (procs, sims) = facts
        let head = st.waiting.first.flatMap {
            Scheduler.blocker(for: $0.id, state: st, procs: procs, config: cfg, resources: { Resources.current() }, now: now)
        }
        var steps: [Int: Lending.Step] = [:]
        if !sims.isEmpty {
            for w in st.simWaits {
                steps[w.id] = Lending.blocker(w, state: st, procs: procs, config: cfg, sims: sims,
                                              resources: { Resources.current() }, now: now)
            }
        }
        return Picture(state: st, config: cfg, headBlocker: head, simSteps: steps, sims: sims, taken: now)
    }

    /// The parts of the state that bear on admits: what a running job measures every few seconds (its usage) is left
    /// out, so that an unchanged queue is not looked at again with ps
    static func key(_ s: State) -> State {
        var k = s
        for i in k.jobs.indices {
            k.jobs[i].usage = nil
            k.jobs[i].childPid = nil
        }
        k.simIdleSince = [:]
        return k
    }

    /// Waits until a look answers (Reason), or until the deadline (nil: none), and returns that answer. The state file
    /// is read every `every`; the queue is looked at with ps (and simctl) only when the parts of it that bear on
    /// admits changed, and every `recheck` seconds (programs outside xq and booted simulators change without it).
    /// One look waits for ps and simctl for at most `lookLimit` (and never past the deadline). While they give no
    /// answer, what the state file tells alone (the caller's items that started, ended or left) is still answered,
    /// marked late; with nothing to tell, the call goes on until the deadline, then says that it does not know.
    /// cursor: from the last answer (nil: now, with nothing seen, so whatever waits already is answered at once)
    public static func wait(scope: Scope, cursor given: Cursor?, until deadline: Date?, lineage: Lineage = .kernel,
                            every: Duration = .seconds(2), recheck: TimeInterval = 30,
                            lookLimit: Duration = .seconds(60)) async -> Answer {
        // Without a cursor: from the first read, with nothing seen
        var cursor = given
        var cache: (key: State, config: Config, picture: Picture, at: Date)?
        while true {
            let st = Store.readState()
            let cfg = Store.config()
            let k = key(st)
            var p: Picture
            if let c = cache, c.key == k, c.config == cfg, Date().timeIntervalSince(c.at) < recheck {
                p = c.picture
                p.state = st
                p.taken = Date()
            } else {
                // On a very busy Mac ps can take minutes: a look never runs past the deadline (by more than a
                // second or two), nor past lookLimit
                let toDeadline = deadline.map { Duration.milliseconds(max(1_000, Int($0.timeIntervalSinceNow * 1_000))) }
                let limit = toDeadline.map { min($0, lookLimit) } ?? lookLimit
                guard let fresh = await picture(state: st, config: cfg, within: limit) else {
                    Log.probes.notice("wait for an admit: ps or simctl gave no answer within \(limit.components.seconds, privacy: .public) s")
                    let passed = Task.isCancelled || deadline.map { Date() >= $0 } ?? false
                    if let a = withoutProbes(state: st, config: cfg, scope: scope, lineage: lineage, cursor: cursor,
                                             deadlinePassed: passed) {
                        return a
                    }
                    try? await Task.sleep(for: every)
                    continue
                }
                p = fresh
                cache = (k, cfg, p, p.taken)
            }
            let passed = Task.isCancelled || deadline.map { Date() >= $0 } ?? false
            var from = cursor ?? Cursor(state: st, time: p.taken, seen: [])
            let a = look(p, scope: scope, lineage: lineage, cursor: from, deadlinePassed: passed)
            if a.reason != nil { return a }
            // Keep what this call started from; items of the caller's that came since are followed from now on
            from.mine = (from.mine ?? [:]).merging(a.cursor.mine ?? [:]) { old, _ in old }
            cursor = from
            try? await Task.sleep(for: every)
        }
    }

    /// When ps or simctl gave no answer: what the state file and the process tree tell alone. An answer when
    /// something of the caller's in the cursor's mine started, ended or left (with what else ended or was given back
    /// since), or when the deadline passed; nil to go on waiting. Marked late either way: what waits for an admit is
    /// not known
    static func withoutProbes(state st: State, config cfg: Config, scope: Scope, lineage: Lineage, cursor: Cursor?,
                              deadlinePassed: Bool) -> Answer? {
        let now = Date()
        func late(_ reason: Reason, _ changes: [Change], _ next: Cursor, ownEnded: Bool = false) -> Answer {
            var a = Answer(reason: reason, policy: Policy.name(cfg), all: scope.anchor == nil, waits: [], unknown: [],
                           others: [], changes: changes, cursor: next, taken: now)
            a.late = true
            a.ownEnded = ownEnded
            return a
        }
        if Policy.byAgent(cfg), let cursor, cursor.mine != nil {
            let current = mine(st, scope: scope, lineage: lineage)
            var changes: [Change] = []
            for d in cursor.ended(in: st) where d.started != nil {
                let took = d.started.map { " after " + Format.duration(Int(d.ended.timeIntervalSince($0))) } ?? ""
                changes.append(Change(kind: "ended", id: d.id, text: "#\(d.id) \(d.label) (\(d.project)) ended: \(Format.status(d.status))\(took)"))
            }
            for (udid, _) in cursor.returns(in: st) {
                changes.append(Change(kind: "returned", id: nil, text: "simulator \(udid.prefix(8)) was given back"))
            }
            let (own, ownEnded) = ownChanges(st, mine: current, cursor: cursor, answered: [])
            if !own.isEmpty || ownEnded {
                // What waits for an admit is not known: the next call compares with the numbers seen before
                return late(.changed, changes + own, Cursor(state: st, time: now, seen: cursor.seen, mine: current),
                            ownEnded: ownEnded)
            }
        }
        guard deadlinePassed else { return nil }
        return late(.deadline, [], cursor ?? Cursor(state: st, time: now, seen: []))
    }
}

extension Snapshot {
    /// What waits for an admit now (under the agent policy; empty under another)
    public var admitWaits: [AdmitWaits.Item] {
        AdmitWaits.items(state: state, headBlocker: headBlocker, simSteps: simWaitSteps, now: taken)
    }
}

extension ProcTable {
    /// The command name of a running process (at most 16 characters), from the kernel
    public static func kernelName(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        return withUnsafeBytes(of: info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
