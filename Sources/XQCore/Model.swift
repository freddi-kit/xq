import Foundation

/// CPU and memory used by a job (sampled every 5 seconds by xq run)
public struct Usage: Codable, Equatable, Sendable {
    /// Current values (cores, GB)
    public var cores = 0.0
    public var gb = 0.0
    /// Average cores and peak memory
    public var avgCores = 0.0
    public var peakGB = 0.0
    public var samples = 0

    public init() {}

    public mutating func add(cores c: Double, gb g: Double) {
        cores = c
        gb = g
        avgCores = (avgCores * Double(samples) + c) / Double(samples + 1)
        peakGB = max(peakGB, g)
        samples += 1
    }
}

/// One queued job (one invocation of xq run)
public struct Job: Codable, Equatable, Identifiable, Sendable {
    public enum Phase: String, Codable, Sendable { case waiting, running }

    /// An admit or a hold, given by an agent (the MCP tools) or a person (xq admit, xq hold, the menu bar)
    public struct Decision: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case admit, hold }

        public var kind: Kind
        /// Why (required for a hold, shown in xq status, the menu and the waiting xq run)
        public var reason: String?
        /// Who decided: "MCP", "xq admit", "menu" and so on
        public var by: String
        public var at: Date

        public init(kind: Kind, reason: String?, by: String, at: Date = Date()) {
            self.kind = kind
            self.reason = reason
            self.by = by
            self.at = at
        }

        /// "admitted (MCP): reason", "held (xq hold): reason"
        public var text: String {
            let r = reason.map { $0.isEmpty ? "" : ": " + $0 } ?? ""
            return (kind == .admit ? "admitted" : "held") + " (\(by))" + r
        }
    }

    public var id: Int
    public var label: String
    /// Where it was started (the project folder)
    public var cwd: String
    public var argv: [String]
    /// The xq run process (if it has died, the job is cleaned up)
    public var wrapperPid: Int32
    /// The process of the command being run (once started)
    public var childPid: Int32?
    public var phase: Phase
    /// Simulators (UDIDs) this job has borrowed
    public var sims: [String]
    public var created: Date
    public var started: Date?
    /// Position in the queue (smaller goes first; jumping the queue sets it below the current front)
    public var order: Double
    /// The Xcode to use (passed to the command via DEVELOPER_DIR)
    public var xcode: Xcode?
    /// Runs alone (does not start while others run, and nothing else starts while it runs)
    public var solo = false
    /// Estimates given with xq run --cores / --mem (nil means automatic)
    public var userCores: Double?
    public var userGB: Double?
    /// Measured usage
    public var usage: Usage?
    /// The policy that admitted the job (xq policy), kept in the history to compare policies
    public var policy: String?
    /// An admit lets the job past the room check (beyond slots); a hold keeps it waiting. nil: the policy decides
    public var decision: Decision?
    /// Under the agent policy: when the job first waited for an agent (agentTimeoutSeconds counts from here)
    public var agentWaitSince: Date?
    /// A turn taken without a command (xq take, the MCP tool take) ends at this time even if nobody gives it back
    public var until: Date?
    /// A take made by the MCP tool take. Its owner is the agent's process, which may run several agents at once
    /// (subagents share it), so its descendants are not taken to be inside the turn: only `inside` is
    public var agentTake = false
    /// For a take: the xq run processes running inside it (started with XQ_JOB_ID set to the take's number)
    public var inside: [Int32] = []
    /// Borrowed every simulator (--sim all): they are not booted
    public var allSims = false
    /// Simulators already lent to the caller (Turn.loansAbove) that the job uses as they are instead of borrowing them
    /// again. While the job only waits, the idle shutdown may shut them down (Config.idleShutdownWhileWaiting); the
    /// job boots them when it starts
    public var loans: [String] = []
    /// What xq run noted about the job's simulators (Note.Kind), as it said them on standard error. xq status and
    /// the MCP tools show them too
    public var notes: [Note] = []

    public struct Note: Codable, Equatable, Sendable {
        /// simUnknown: xq cannot tell which simulators the command uses, so none is borrowed. simHeld: one is
        /// already lent to the shell or a process above it, and used as it is. simLent: one is lent to someone
        /// else, so the job waits for it. simNeverLent: one is in neverUse, so it is not borrowed
        public var kind: String
        public var text: String

        public init(_ kind: String, _ text: String) {
            self.kind = kind
            self.text = text
        }

        /// "note simUnknown: <text>", as xq run and xq status print it
        public var line: String { "note \(kind): \(text)" }

        /// A simulator already lent to the caller (Turn.loansAbove), which user ("job", "turn", "command") uses as it is
        public static func held(_ l: Lease, by user: String) -> Note {
            Note("simHeld", "\(l.name) is already yours (lent to \(l.holder)), so the \(user) uses it as it is")
        }
    }

    /// xq cannot tell which simulators the command uses (a note simUnknown)
    public var simsUnknown: Bool { notes.contains { $0.kind == "simUnknown" } }

    public init(id: Int, label: String, cwd: String, argv: [String], wrapperPid: Int32, sims: [String],
                xcode: Xcode? = nil, created: Date = Date()) {
        self.id = id
        self.label = label
        self.cwd = cwd
        self.argv = argv
        self.wrapperPid = wrapperPid
        self.phase = .waiting
        self.sims = sims
        self.created = created
        self.order = Double(id)
        self.xcode = xcode
    }

    // Also reads state.json from older versions (missing fields get defaults)
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? "?"
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        argv = try c.decodeIfPresent([String].self, forKey: .argv) ?? []
        wrapperPid = try c.decode(Int32.self, forKey: .wrapperPid)
        childPid = try c.decodeIfPresent(Int32.self, forKey: .childPid)
        phase = try c.decodeIfPresent(Phase.self, forKey: .phase) ?? .waiting
        sims = try c.decodeIfPresent([String].self, forKey: .sims) ?? []
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        started = try c.decodeIfPresent(Date.self, forKey: .started)
        order = try c.decodeIfPresent(Double.self, forKey: .order) ?? Double(id)
        xcode = try? c.decodeIfPresent(Xcode.self, forKey: .xcode)
        solo = try c.decodeIfPresent(Bool.self, forKey: .solo) ?? false
        userCores = try c.decodeIfPresent(Double.self, forKey: .userCores)
        userGB = try c.decodeIfPresent(Double.self, forKey: .userGB)
        usage = try? c.decodeIfPresent(Usage.self, forKey: .usage)
        policy = try c.decodeIfPresent(String.self, forKey: .policy)
        decision = try? c.decodeIfPresent(Decision.self, forKey: .decision)
        agentWaitSince = try? c.decodeIfPresent(Date.self, forKey: .agentWaitSince)
        until = try? c.decodeIfPresent(Date.self, forKey: .until)
        agentTake = try c.decodeIfPresent(Bool.self, forKey: .agentTake) ?? false
        inside = try c.decodeIfPresent([Int32].self, forKey: .inside) ?? []
        allSims = try c.decodeIfPresent(Bool.self, forKey: .allSims) ?? false
        loans = try c.decodeIfPresent([String].self, forKey: .loans) ?? []
        notes = (try? c.decodeIfPresent([Note].self, forKey: .notes)) ?? []
    }

    public var admitted: Bool { decision?.kind == .admit }
    /// A turn taken without a command (xq take, the MCP tool take): it holds a slot, and its simulators, until it is
    /// given back. xq run always has a command, so an empty one marks a take (older versions of xq keep it as it is)
    public var isTake: Bool { argv.isEmpty }
    public var held: Bool { decision?.kind == .hold }

    /// The processes whose descendants run inside the job once it runs: its xq run, or a take's owner, plus the xq
    /// runs inside a take. An MCP take's owner is left out: other agents in the same process are not inside its turn
    public var roots: [Int32] { (agentTake ? [] : [wrapperPid]) + inside }

    /// Identifies the project (the -derivedDataPath if given, otherwise the folder it was started in).
    /// Jobs with the same key do not run at the same time (they would fight over DerivedData),
    /// except when both only read build products (test-without-building), or, with exclusiveDerivedData off, both are
    /// tests (see isTest)
    public var projectKey: String {
        if let i = argv.firstIndex(of: "-derivedDataPath"), i + 1 < argv.count { return (argv[i + 1] as NSString).standardizingPath }
        return (cwd as NSString).standardizingPath
    }

    /// Runs tests: xcodebuild with only test actions, or another command (a UI test script and the like) that borrows
    /// a simulator. Tests may share a DerivedData with each other
    public var isTest: Bool {
        XcodeAction.isXcodebuild(argv) ? XcodeAction.testsOnly(argv) : !sims.isEmpty
    }

    /// Only runs tests that are already built (xcodebuild test-without-building), so it does not write the build products
    public var readsProductsOnly: Bool { XcodeAction.readsProductsOnly(argv) }

    /// Must not run at the same time as other: the same DerivedData, unless both only read build products, or
    /// (exclusiveDerivedData off) both are tests
    public func clashes(with other: Job, exclusiveDerivedData: Bool = true) -> Bool {
        guard projectKey == other.projectKey else { return false }
        return !XcodeAction.mayShare(readsProductsOnly, isTest, other.readsProductsOnly, other.isTest,
                                     exclusive: exclusiveDerivedData)
    }

    /// Project name (last component of the folder)
    public var project: String { (cwd as NSString).lastPathComponent }
}

/// A simulator lease (xq sim take, or xq run --sim)
public struct Lease: Codable, Equatable, Sendable {
    public var udid: String
    public var name: String
    public var label: String
    /// The job that borrowed it (for xq run --sim). Returned when that job ends
    public var jobId: Int?
    /// Treated as returned after this time (for xq sim take)
    public var until: Date?
    public var since: Date
    /// Treated as returned once this process exits (xq sim take --owner, or the agent for the MCP tool sim_take;
    /// nothing is left behind if the script is killed)
    public var ownerPid: Int32?
    /// The number it got while it waited (xq sim take, the MCP tool sim_take)
    public var id: Int?
    /// Borrowed with the MCP tool sim_take: ownerPid is the agent's process
    public var agent = false
    /// The shell that ran xq sim take (its parent). A loan without an owner is still that shell's: a job started
    /// under it uses the simulator as it is instead of waiting for the loan
    public var taker: Int32?
    /// Lent to boot a simulator that was shut down: until rampSeconds have passed, the next boot waits to see its load
    /// (Scheduler.bootBlocker)
    public var boot = false
    /// Held by xq while it shuts the simulator down: a job that uses it (named, or as one of its Job.loans) waits until
    /// it is done, then boots it
    public var shutdown = false

    public init(udid: String, name: String, label: String, jobId: Int? = nil, until: Date? = nil, since: Date = Date(),
                ownerPid: Int32? = nil, id: Int? = nil, agent: Bool = false, taker: Int32? = nil, boot: Bool = false,
                shutdown: Bool = false) {
        self.udid = udid
        self.name = name
        self.label = label
        self.jobId = jobId
        self.until = until
        self.since = since
        self.ownerPid = ownerPid
        self.id = id
        self.agent = agent
        self.taker = taker
        self.boot = boot
        self.shutdown = shutdown
    }

    /// Who has it, as people see it: "#13 label" for one borrowed with a number, the label otherwise (a job's lease
    /// already reads "#12 label")
    public var holder: String { id.map { "#\($0) \(label)" } ?? label }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        udid = try c.decode(String.self, forKey: .udid)
        name = try c.decode(String.self, forKey: .name)
        label = try c.decode(String.self, forKey: .label)
        jobId = try c.decodeIfPresent(Int.self, forKey: .jobId)
        until = try c.decodeIfPresent(Date.self, forKey: .until)
        since = try c.decode(Date.self, forKey: .since)
        ownerPid = try c.decodeIfPresent(Int32.self, forKey: .ownerPid)
        id = try c.decodeIfPresent(Int.self, forKey: .id)
        agent = try c.decodeIfPresent(Bool.self, forKey: .agent) ?? false
        taker = try c.decodeIfPresent(Int32.self, forKey: .taker)
        boot = try c.decodeIfPresent(Bool.self, forKey: .boot) ?? false
        shutdown = try c.decodeIfPresent(Bool.self, forKey: .shutdown) ?? false
    }
}

/// Someone waiting to borrow a simulator (xq sim take, the MCP tool sim_take). Each simulator has its own line,
/// apart from the queue of jobs: waits for it are served in the order they came, and a job that needs it and came
/// earlier goes first. A wait that would boot a shut-down simulator needs room as a job beyond slots does
/// (Scheduler.bootBlocker). Once lent, the wait becomes a Lease with the same number
public struct SimWait: Codable, Equatable, Sendable {
    /// A number from the same counter as jobs
    public var id: Int
    public var udid: String
    public var name: String
    public var label: String
    /// The process that waits (xq sim take, or the MCP server). The wait is dropped when it exits
    public var waiter: Int32
    /// The lease's ownerPid once lent
    public var owner: Int32?
    public var minutes: Int
    public var since: Date
    /// Made by the MCP tool sim_take
    public var agent = false
    /// The lease's taker once lent (the shell that ran xq sim take)
    public var taker: Int32?
    /// The simulator is booted once lent (not with xq sim take --no-boot)
    public var boots = true
    /// An admit lets it boot the simulator without the room check (xq admit, the MCP tool admit, the menu)
    public var decision: Job.Decision?
    /// Under the agent policy: when it first waited for an agent to admit the boot (agentTimeoutSeconds counts from here)
    public var agentWaitSince: Date?

    public init(id: Int, udid: String, name: String, label: String, waiter: Int32, owner: Int32?, minutes: Int,
                since: Date = Date(), agent: Bool = false, taker: Int32? = nil, boots: Bool = true) {
        self.id = id
        self.udid = udid
        self.name = name
        self.label = label
        self.waiter = waiter
        self.owner = owner
        self.minutes = minutes
        self.since = since
        self.agent = agent
        self.taker = taker
        self.boots = boots
    }

    /// Admitted: it may boot the simulator without the room check
    public var admitted: Bool { decision?.kind == .admit }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        udid = try c.decode(String.self, forKey: .udid)
        name = try c.decode(String.self, forKey: .name)
        label = try c.decode(String.self, forKey: .label)
        waiter = try c.decode(Int32.self, forKey: .waiter)
        owner = try c.decodeIfPresent(Int32.self, forKey: .owner)
        minutes = try c.decode(Int.self, forKey: .minutes)
        since = try c.decode(Date.self, forKey: .since)
        agent = try c.decodeIfPresent(Bool.self, forKey: .agent) ?? false
        taker = try c.decodeIfPresent(Int32.self, forKey: .taker)
        boots = try c.decodeIfPresent(Bool.self, forKey: .boots) ?? true
        decision = try c.decodeIfPresent(Job.Decision.self, forKey: .decision)
        agentWaitSince = try c.decodeIfPresent(Date.self, forKey: .agentWaitSince)
    }
}

/// A numbered loan or wait (xq sim take, the MCP tool sim_take) that has ended, and how, so that giving it back
/// again says what became of it instead of an error (State.returnedLoans)
public struct ReturnedLoan: Codable, Equatable, Sendable {
    /// How it ended
    public enum How: String, Sendable {
        /// The loan was given back (xq sim give, the MCP tool sim_give, the menu)
        case given
        /// The loan's owner process (--owner, or the agent of sim_take) exited
        case ownerExited
        /// The loan ran out after its minutes
        case ranOut
        /// The job the loan belonged to ended
        case jobEnded
        /// The wait was given up before it was lent (xq sim give, Ctrl-C, --no-wait, the menu)
        case withdrawn
        /// The wait's process (xq sim take, or the MCP server) exited before it was lent
        case waiterExited
    }

    public var id: Int
    /// The simulator's name
    public var name: String
    public var label: String
    /// A How. Kept as a string, so that a kind a newer xq writes does not make the state unreadable
    public var how: String
    /// Who gave it back or up (given, withdrawn): "xq sim give", "MCP", "menu", "Ctrl-C" and so on
    public var by: String?
    /// The process that exited (ownerExited, waiterExited)
    public var pid: Int32?
    /// The loan's length (ranOut)
    public var minutes: Int?
    /// The job that ended (jobEnded)
    public var jobId: Int?
    /// Borrowed or waited for by an agent (the MCP tool sim_take)
    public var agent = false
    public var at: Date

    public init(_ how: How, id: Int, name: String, label: String, by: String? = nil, pid: Int32? = nil,
                minutes: Int? = nil, jobId: Int? = nil, agent: Bool = false, at: Date) {
        self.id = id
        self.name = name
        self.label = label
        self.how = how.rawValue
        self.by = by
        self.pid = pid
        self.minutes = minutes
        self.jobId = jobId
        self.agent = agent
        self.at = at
    }

    /// The loan l, ended this way
    public init(_ how: How, _ l: Lease, by: String? = nil, at: Date) {
        let minutes = l.until.map { Int(($0.timeIntervalSince(l.since) / 60).rounded()) }
        self.init(how, id: l.id ?? 0, name: l.name, label: l.label, by: by, pid: how == .ownerExited ? l.ownerPid : nil,
                  minutes: how == .ranOut ? minutes : nil, jobId: how == .jobEnded ? l.jobId : nil, agent: l.agent, at: at)
    }

    /// The wait w, ended this way before it was lent
    public init(_ how: How, _ w: SimWait, by: String? = nil, at: Date) {
        self.init(how, id: w.id, name: w.name, label: w.label, by: by, pid: how == .waiterExited ? w.waiter : nil,
                  agent: w.agent, at: at)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "?"
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? "?"
        how = try c.decodeIfPresent(String.self, forKey: .how) ?? ""
        by = try c.decodeIfPresent(String.self, forKey: .by)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid)
        minutes = try c.decodeIfPresent(Int.self, forKey: .minutes)
        jobId = try c.decodeIfPresent(Int.self, forKey: .jobId)
        agent = try c.decodeIfPresent(Bool.self, forKey: .agent) ?? false
        at = try c.decode(Date.self, forKey: .at)
    }

    public var kind: How? { How(rawValue: how) }

    /// Lent before it ended (a loan), rather than a wait given up or dropped
    public var wasLent: Bool { kind.map { $0 != .withdrawn && $0 != .waiterExited } ?? true }

    /// How it ended, in a few words: "given back (xq sim give)", "its owner (pid 4242) exited", "ran out after 60 min"
    public var reason: String? {
        switch kind {
        case .given: "given back" + (by.map { " (\($0))" } ?? "")
        case .ownerExited: agent ? "the agent that borrowed it exited" : "its owner" + (pid.map { " (pid \($0))" } ?? "") + " exited"
        case .ranOut: "ran out" + (minutes.map { " after \($0) min" } ?? "")
        case .jobEnded: "its job" + (jobId.map { " #\($0)" } ?? "") + " ended"
        case .withdrawn: "given up" + (by.map { " (\($0))" } ?? "")
        case .waiterExited: agent ? "the agent that waited for it exited" : "its xq sim take" + (pid.map { " (pid \($0))" } ?? "") + " exited"
        case nil: nil
        }
    }

    /// "#13 screenshots (iPhone 17e) was already returned at 12:04: its owner (pid 4242) exited"
    public func text(now: Date = Date()) -> String {
        let when = Format.clock(at, now: now)
        let what = wasLent ? "was already returned \(when)" : "was already withdrawn \(when), before it was lent"
        return "#\(id) \(label) (\(name)) \(what)" + (reason.map { ": " + $0 } ?? "")
    }
}

/// Record of a finished job
public struct Done: Codable, Equatable, Sendable {
    public var id: Int
    public var label: String
    public var project: String
    /// Exit code (128 + signal if killed by a signal). nil means it was cancelled before starting
    public var status: Int32?
    public var started: Date?
    public var ended: Date
    /// The Xcode used (e.g. Xcode 27.0)
    public var xcode: String?
    /// Average cores and peak memory (only when measured; used for later estimates)
    public var avgCores: Double?
    public var peakGB: Double?
    /// The policy that admitted the job
    public var policy: String? = nil
}

/// Shared state (state.json)
public struct State: Codable, Equatable, Sendable {
    public var nextId = 1
    public var jobs: [Job] = []
    public var leases: [Lease] = []
    /// Waits to borrow a simulator, in the order they came
    public var simWaits: [SimWait] = []
    /// The numbers of the last waits given up on purpose (Lending.cancel), so that their waiters stop
    public var withdrawn: [Int] = []
    public static let withdrawnLimit = 50
    /// The last numbered loans and waits that ended, and how (noteReturned), so that giving one back again says what
    /// became of it
    public var returnedLoans: [ReturnedLoan] = []
    public static let returnedLimit = 100
    public var history: [Done] = []
    /// For booted but unused simulators, when they became unused (per UDID).
    /// Stored in idle.json rather than state.json (an older xq rewriting state.json would drop fields it doesn't know)
    public var simIdleSince: [String: Date] = [:]
    /// When each simulator was last given back (its lease ended, or the job that named it left the queue), per UDID.
    /// Apps that were already running then were left by whoever held it, so they do not keep it booted (Scheduler.idleSims).
    /// Kept up to date by Store.update and stored in returned.json, like simIdleSince
    public var simReturned: [String: Date] = [:]

    enum CodingKeys: String, CodingKey { case nextId, jobs, leases, simWaits, withdrawn, returnedLoans, history }

    public init() {}

    public static let historyLimit = 50

    public var running: [Job] { jobs.filter { $0.phase == .running } }
    /// Simulators xq holds for someone: lent, or named by a job (waiting ones included)
    public var heldSims: Set<String> { Set(leases.map(\.udid)).union(jobs.flatMap(\.sims)) }
    /// Simulators lent right now: leased, or named by a running job or turn. A waiting job has not been lent its
    /// simulators, so leaving the queue gives nothing back (Store.update notes returns from this)
    public var lentSims: Set<String> { Set(leases.map(\.udid)).union(running.flatMap(\.sims)) }
    /// Waiting jobs (in queue order)
    public var waiting: [Job] { jobs.filter { $0.phase == .waiting }.sorted { ($0.order, $0.id) < ($1.order, $1.id) } }

    /// Jump the queue: move to the front of the waiting jobs. Running jobs are not stopped
    @discardableResult
    public mutating func moveToFront(_ id: Int) -> Bool {
        guard let i = jobs.firstIndex(where: { $0.id == id && $0.phase == .waiting }) else { return false }
        let front = waiting.first?.order ?? jobs[i].order
        if waiting.first?.id != id { jobs[i].order = front - 1 }
        return true
    }

    /// Admit or hold a waiting job, or clear its decision (nil). Clearing also restarts the agent timeout.
    /// Returns false when the job is not waiting
    @discardableResult
    public mutating func decide(_ id: Int, _ decision: Job.Decision?) -> Bool {
        guard let i = jobs.firstIndex(where: { $0.id == id && $0.phase == .waiting }) else { return false }
        jobs[i].decision = decision
        if decision == nil { jobs[i].agentWaitSince = nil }
        return true
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nextId = try c.decodeIfPresent(Int.self, forKey: .nextId) ?? 1
        jobs = try c.decodeIfPresent([Job].self, forKey: .jobs) ?? []
        leases = try c.decodeIfPresent([Lease].self, forKey: .leases) ?? []
        simWaits = try c.decodeIfPresent([SimWait].self, forKey: .simWaits) ?? []
        withdrawn = try c.decodeIfPresent([Int].self, forKey: .withdrawn) ?? []
        // Only for answers: a list that cannot be read is dropped rather than making the state unreadable
        returnedLoans = (try? c.decodeIfPresent([ReturnedLoan].self, forKey: .returnedLoans)) ?? []
        history = try c.decodeIfPresent([Done].self, forKey: .history) ?? []
    }

    /// Remember how a numbered loan or wait ended (one without a number is never given back by number)
    public mutating func noteReturned(_ r: ReturnedLoan) {
        guard r.id > 0 else { return }
        returnedLoans.removeAll { $0.id == r.id }
        returnedLoans.append(r)
        if returnedLoans.count > Self.returnedLimit { returnedLoans.removeFirst(returnedLoans.count - Self.returnedLimit) }
    }

    /// How numbered loan or wait id ended, if it did and is still remembered
    public func returned(_ id: Int) -> ReturnedLoan? { returnedLoans.last { $0.id == id } }

    public mutating func record(_ job: Job, status: Int32?, at now: Date = Date()) {
        let u = job.usage.flatMap { $0.samples >= 2 ? $0 : nil }   // runs under 10 seconds are not used for estimates
        history.append(Done(id: job.id, label: job.label, project: job.project, status: status, started: job.started, ended: now,
                            xcode: job.xcode?.short, avgCores: u?.avgCores, peakGB: u?.peakGB, policy: job.policy))
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
    }
}

/// Settings (config.json)
public struct Config: Codable, Equatable, Sendable {
    /// Number of jobs that may always run (an xcodebuild outside xq also counts as one)
    public var slots = 1
    // The following are automatic when omitted (xq computes them from the machine and past jobs). A written value wins
    /// Maximum number of jobs running at once
    public var maxSlots: Int?
    /// Per-job estimate: CPU cores
    public var jobCores: Double?
    /// Per-job estimate: memory (GB, including the simulator)
    public var jobGB: Double?
    /// Memory to keep free for other work (GB)
    public var reserveGB: Double?
    /// Rule for adding more: thermal state at or below this (0 nominal, 1 fair, 2 serious)
    public var maxThermal = 1
    /// Rule for adding more: this many seconds since the last job started (to see its startup load first)
    public var rampSeconds = 90.0
    /// nice value for commands (0 means none)
    public var nice: Int32 = 10
    /// If a process with one of these names runs outside xq, treat it as busy and wait
    public var watch = ["xcodebuild"]
    /// Simulators never lent out (UDIDs)
    public var neverUse: [String] = []
    /// Simulators never shut down (UDIDs), not even by sim tidy
    public var keepBooted: [String] = []
    /// At most this many simulators booted at once: beyond it, booting one for a loan (xq sim take, the MCP tool
    /// sim_take) waits. Every booted simulator counts, also those of jobs and those booted outside xq. nil: no limit
    public var maxBootedSimulators: Int?
    /// Lease length for xq sim take (minutes)
    public var leaseMinutes = 60
    /// Shut down a simulator after it has been unused for this many minutes (checked by the menu bar app; 0 disables).
    /// Borrowing one (xq run --sim, xq sim take) boots it if it is shut down
    public var idleShutdownMinutes = 3
    /// For idle shutdown: an idb_companion (idb's helper, which stays running for each simulator it has touched) never keeps a
    /// simulator booted, whenever it started. false: it counts like any other process that names the simulator
    public var idleShutdownIgnoresIdb = true
    /// Idle shutdown also counts down for a simulator that only waiting jobs hold: one a waiting job named, or one lent
    /// to a caller whose job waits in the queue and uses it as it is (Job.loans). The job boots it when it starts
    public var idleShutdownWhileWaiting = true
    /// When adding one more, allow it if any CPU is free at all (even less than one job's estimate). Memory and thermal state are still checked
    public var squeeze = false
    /// Allow CPU load up to this many cores (defaults to the core count; set it higher to pack in more)
    public var coreLimit: Double?
    /// When measuring free CPU, subtract the cores used by jobs running inside xq from the load (when cpuScope is machine)
    public var discountOwnJobs = false
    /// How free CPU is measured. builds: count only cores used by builds and simulators (ignores other apps).
    /// machine: usage of the whole machine
    public var cpuScope = "builds"
    /// The policy that decides whether one more job fits beyond slots (xq policy). Built-in: "cores" (the default; CPU cores,
    /// using squeeze, coreLimit, cpuScope and discountOwnJobs above) and "sims" (a job is a build plus one simulator; the limit
    /// comes from memory or maxSlots; adding one checks free memory, memory pressure, thermal state and ramp-up, not CPU).
    /// "agent" waits for an agent (the MCP tool admit) or a person (xq admit) to admit each job beyond slots.
    /// Anything else names a JavaScript file: "name" for policies/name.js in the xq folder, or a path to a .js file.
    /// XQ_POLICY overrides it for one process
    public var policy: String?
    /// For the agent policy: after this many seconds without an admit or a hold, the built-in rule (cores) decides.
    /// 0 waits for an agent forever
    public var agentTimeoutSeconds = 0.0
    /// A DerivedData folder is used by one job at a time, except test-without-building jobs, which may share it.
    /// Off: tests (xcodebuild test, test-without-building, and other commands run with --sim) may share it too,
    /// at the risk of two tests that build first colliding on the build database
    public var exclusiveDerivedData = true

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        slots = try c.decodeIfPresent(Int.self, forKey: .slots) ?? d.slots
        // Zero or negative values are treated as unset (automatic)
        maxSlots = try c.decodeIfPresent(Int.self, forKey: .maxSlots).flatMap { $0 > 0 ? $0 : nil }
        jobCores = try c.decodeIfPresent(Double.self, forKey: .jobCores).flatMap { $0 > 0 ? $0 : nil }
        jobGB = try c.decodeIfPresent(Double.self, forKey: .jobGB).flatMap { $0 > 0 ? $0 : nil }
        reserveGB = try c.decodeIfPresent(Double.self, forKey: .reserveGB).flatMap { $0 >= 0 ? $0 : nil }
        maxThermal = try c.decodeIfPresent(Int.self, forKey: .maxThermal) ?? d.maxThermal
        rampSeconds = try c.decodeIfPresent(Double.self, forKey: .rampSeconds) ?? d.rampSeconds
        nice = try c.decodeIfPresent(Int32.self, forKey: .nice) ?? d.nice
        watch = try c.decodeIfPresent([String].self, forKey: .watch) ?? d.watch
        neverUse = try c.decodeIfPresent([String].self, forKey: .neverUse) ?? d.neverUse
        keepBooted = try c.decodeIfPresent([String].self, forKey: .keepBooted) ?? d.keepBooted
        maxBootedSimulators = try c.decodeIfPresent(Int.self, forKey: .maxBootedSimulators).flatMap { $0 > 0 ? $0 : nil }
        leaseMinutes = try c.decodeIfPresent(Int.self, forKey: .leaseMinutes) ?? d.leaseMinutes
        idleShutdownMinutes = try c.decodeIfPresent(Int.self, forKey: .idleShutdownMinutes) ?? d.idleShutdownMinutes
        idleShutdownIgnoresIdb = try c.decodeIfPresent(Bool.self, forKey: .idleShutdownIgnoresIdb) ?? d.idleShutdownIgnoresIdb
        idleShutdownWhileWaiting = try c.decodeIfPresent(Bool.self, forKey: .idleShutdownWhileWaiting) ?? d.idleShutdownWhileWaiting
        squeeze = try c.decodeIfPresent(Bool.self, forKey: .squeeze) ?? d.squeeze
        coreLimit = try c.decodeIfPresent(Double.self, forKey: .coreLimit).flatMap { $0 > 0 ? $0 : nil }
        discountOwnJobs = try c.decodeIfPresent(Bool.self, forKey: .discountOwnJobs) ?? d.discountOwnJobs
        cpuScope = try c.decodeIfPresent(String.self, forKey: .cpuScope) ?? d.cpuScope
        policy = try c.decodeIfPresent(String.self, forKey: .policy)
        agentTimeoutSeconds = max(0, try c.decodeIfPresent(Double.self, forKey: .agentTimeoutSeconds) ?? d.agentTimeoutSeconds)
        exclusiveDerivedData = try c.decodeIfPresent(Bool.self, forKey: .exclusiveDerivedData) ?? d.exclusiveDerivedData
    }
}

/// What an xcodebuild command line does
public enum XcodeAction {
    /// Actions that write build products into DerivedData
    static let writing: Set<String> = ["build", "build-for-testing", "test", "archive", "analyze", "clean", "install",
                                       "installsrc", "installhdrs", "installloc", "docbuild"]

    /// Every xcodebuild action
    public static let all: Set<String> = writing.union(["test-without-building"])

    /// True when the command runs xcodebuild directly (xcrun and env may come first)
    public static func isXcodebuild(_ argv: [String]) -> Bool { argv.contains(where: isXcodebuild) }

    static func isXcodebuild(_ word: String) -> Bool { (word as NSString).lastPathComponent == "xcodebuild" }

    /// Actions that run tests
    static let testing: Set<String> = ["test", "test-without-building"]

    /// True when the command is xcodebuild with test or test-without-building and no other action.
    /// Any other action word anywhere (even as a scheme name) counts as building, which errs on the safe side
    public static func testsOnly(_ argv: [String]) -> Bool {
        guard let x = argv.firstIndex(where: isXcodebuild) else { return false }
        let rest = argv[(x + 1)...]
        return rest.contains(where: testing.contains) && !rest.contains(where: all.subtracting(testing).contains)
    }

    /// True when the command is xcodebuild test-without-building and nothing that builds
    public static func readsProductsOnly(_ argv: [String]) -> Bool {
        testsOnly(argv) && !argv.contains("test")
    }

    /// Whether two jobs may use one DerivedData at the same time. Jobs that only read build products always may.
    /// Other tests may only when exclusiveDerivedData is off (two tests that build at once can collide on the build database)
    static func mayShare(_ aReads: Bool, _ aTest: Bool, _ bReads: Bool, _ bTest: Bool, exclusive: Bool) -> Bool {
        (aReads && bReads) || (!exclusive && aTest && bTest)
    }
}

extension Config {
    /// Whether a simulator is in neverUse (UDIDs compared without case)
    public func neverLends(_ udid: String) -> Bool {
        neverUse.contains { $0.caseInsensitiveCompare(udid) == .orderedSame }
    }
}
