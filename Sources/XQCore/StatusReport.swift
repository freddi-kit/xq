import Foundation

/// What `xq status --json` writes and the MCP tool status returns as structured content: the same snapshot as the text
/// of xq status (Format.report), built from the same values, so the two cannot disagree.
///
/// The field names are part of xq's interface (docs/how-it-works.md, "Machine-readable status"): new fields may be
/// added in any version, and existing ones are not renamed or removed within a major version (or, while xq is 0.x,
/// within a minor one). `schema` changes only when a field is renamed or removed, or changes its meaning. A value that
/// is unknown or does not apply is left out, or is null: readers treat both the same.
public struct StatusReport: Codable, Equatable, Sendable {
    /// The shape of the JSON (StatusReport.schemaVersion)
    public var schema = StatusReport.schemaVersion
    /// The version of xq that wrote it
    public var version = XQVersion.current
    /// When the snapshot was taken
    public var taken: Date
    /// Only from the MCP server: the version of xq installed now (the same as version unless xq was reinstalled since
    /// the server started)
    public var installedVersion: String?
    /// Only from the MCP server: xq was reinstalled since the server started, so it should be restarted
    public var restartNeeded: Bool?
    /// The policy in use, and the config file
    public var policy: String
    public var config: String
    public var slots: Int
    /// The slots and the policy in words, as on the second line of xq status
    public var slotText: String
    /// Whether one more job fits now
    public var room: Room
    /// What the policy said about the next job (a script's answer; "builtin" when the built-in rule decides)
    public var policyAnswer: PolicyAnswer
    public var machine: Machine
    /// The same numbers as the headings of xq status and the menu bar
    public var counts: Snapshot.Counts
    public var running: [JobInfo]
    /// Waiting jobs in queue order
    public var waiting: [WaitingJob]
    /// Waits to borrow a simulator, by number (listed under Waiting after the jobs)
    public var simulatorWaits: [SimWaitInfo]
    /// Simulator loans that no job uses (xq sim take, the MCP tool sim_take), by number: each is someone's work of its
    /// own, as counts.loans counts them. A loan that a job uses is in that job's loans instead
    public var loans: [OwnLoan]
    /// Watched programs running outside xq
    public var outside: [Outside]
    /// Simulators worth showing (booted, lent, waited for, used outside xq or named in the settings). Left out when
    /// the simulators were not read
    public var simulators: [SimInfo]?
    /// Recently finished jobs, newest first
    public var recent: [DoneInfo]
    /// What gave no answer within its time limit (Probes.Probe: cpu, processes, simulators, policy, lock), sorted;
    /// empty when all answered. While processes is here, outside is empty because it is unknown, not because nothing
    /// runs outside xq
    public var late: [String]
    /// Set when simulators is the last list xq kept (simctl gave no answer in time, or xq status --fast), not one made
    /// just now: when that list was made
    public var simulatorsAsOf: Date?
    /// Under the agent policy, what waits for an admit (AdmitWaits.items: the head of the queue, and simulator boots
    /// for loans), in number order. Left out under another policy, where nothing waits for one
    public var waitingForAdmit: [AdmitWait]?

    /// The shape of the JSON of xq status --json, xq history --json, xq sim list --json and the MCP tools status,
    /// history and sim_list
    public static let schemaVersion = 1

    public init(_ snap: Snapshot, history: Int = 5, now: Date = Date()) {
        let st = snap.state
        let room = snap.room
        taken = snap.taken
        policy = Policy.name(snap.config)
        config = Store.activeConfig.name
        slots = max(1, snap.config.slots)
        slotText = snap.slotText
        self.room = Room(fits: room.fits, reason: room.reason, text: snap.roomText)
        policyAnswer = PolicyAnswer(snap.policy)
        machine = Machine(snap)
        counts = snap.counts
        running = st.running.map { JobInfo($0, in: snap, now: now) }
        let queue = st.waiting
        waiting = queue.enumerated().map { i, j in
            // Only the head has its own blocker (as xq status shows it); the others wait behind it
            let b: Scheduler.Blocker? = i == 0 ? snap.headBlocker : .ahead(queue[0])
            return WaitingJob(job: JobInfo(j, in: snap, now: now), position: i + 1, blocker: b.map { Blocker($0, job: j) })
        }
        simulatorWaits = snap.simWaits.map { SimWaitInfo($0, in: snap, now: now) }
        loans = st.loans.filter { snap.users(of: $0).isEmpty }.sorted { ($0.id ?? 0, $0.since) < ($1.id ?? 0, $1.since) }
            .map { OwnLoan($0, now: now) }
        outside = ProcTable.collapsed(snap.foreign).map(Outside.init)
        simulators = snap.sims.isEmpty ? nil : snap.notableSims.map { SimInfo($0, in: snap, now: now) }
        recent = st.history.suffix(max(0, history)).reversed().map(DoneInfo.init)
        late = snap.late.map(\.rawValue).sorted()
        simulatorsAsOf = snap.simsAsOf
        if Policy.byAgent(snap.config) { waitingForAdmit = snap.admitWaits.map { AdmitWait($0, now: now) } }
    }

    // MARK: Parts

    /// One thing that waits for an admit (AdmitWaits.Item), as wait_for_admit lists it
    public struct AdmitWait: Codable, Equatable, Sendable {
        public var id: Int
        /// "job", "turn" or "boot" (the boot of a shut-down simulator for a loan)
        public var kind: String
        public var label: String
        /// A job's or a turn's project
        public var project: String?
        /// The simulator a boot is for
        public var simulator: String?
        /// Since when it waits for an admit
        public var since: Date
        public var seconds: Int
        /// Seconds until the built-in rule decides instead (agentTimeoutSeconds), if set
        public var builtinRuleInSeconds: Int?
        /// As the line `Waiting for an admit:` says it
        public var text: String

        public init(_ i: AdmitWaits.Item, now: Date = Date()) {
            id = i.id
            kind = i.kind.rawValue
            label = i.label
            project = i.project
            simulator = i.simulator
            since = i.since
            seconds = max(0, Int(now.timeIntervalSince(i.since)))
            builtinRuleInSeconds = i.left
            text = i.text(now: now)
        }
    }

    public struct Room: Codable, Equatable, Sendable {
        public var fits: Bool
        /// Why, in short (as the menu says it)
        public var reason: String
        /// As the third line of xq status says it
        public var text: String
    }

    public struct PolicyAnswer: Codable, Equatable, Sendable {
        /// "builtin" (the built-in rule decides, or the policy was not asked), "decided" or "failed"
        public var kind: String
        public var allow: Bool?
        public var reason: String?
        /// Why a policy script failed
        public var error: String?

        public init(_ o: Policy.Outcome) {
            switch o {
            case .builtin: kind = "builtin"
            case .decided(let d): kind = "decided"; allow = d.allow; reason = d.reason
            case .failed(let why): kind = "failed"; error = why
            }
        }
    }

    public struct Machine: Codable, Equatable, Sendable {
        public var cores: Int
        /// Cores in use, measured over half a second (null when not measured)
        @ExplicitNull public var busyCores: Double?
        public var load1: Double
        public var availableGB: Double
        public var totalGB: Double
        /// "normal", "warning" or "critical"
        public var memoryPressure: String
        /// "normal", "warm", "hot" or "very hot"
        public var thermal: String
        /// Cores used by builds and simulators
        public var buildCores: Double
        /// Cores used by jobs running inside xq
        public var ownCores: Double
        /// As the first line of xq status says it
        public var text: String
        /// The last minute of CPU samples (CPUHistory, Policy.cpuMinute; the same keys as ctx.machine). Average and
        /// peak cores in use, weighted by how long each sample measured: null when the CPU was not sampled
        @ExplicitNull public var busyCoresAvg: Double?
        @ExplicitNull public var busyCoresPeak: Double?
        /// How many samples, and how many seconds they cover (0 when not sampled)
        public var cpuSamples: Int
        public var cpuSeconds: Double
        /// The samples reach back far enough and average near all cores
        public var cpuNearFull: Bool
        /// Efficiency cores (Apple silicon): how many, in use in this sample, and on average over the minute. null on
        /// a Mac with one kind of core
        @ExplicitNull public var efficiencyCores: Int?
        @ExplicitNull public var busyEfficiencyCores: Double?
        @ExplicitNull public var busyEfficiencyAvg: Double?
        /// The efficiency cores have been near full for the last minute
        public var efficiencyFull: Bool
        /// The fact lines under the Machine line of xq status (CPU near full, E-cores full); empty when none
        public var notes: [String]

        init(_ snap: Snapshot) {
            let r = snap.resources
            cores = r.cores
            busyCores = r.busyCores
            load1 = r.load1
            availableGB = r.availableGB
            totalGB = r.totalGB
            memoryPressure = Resources.pressureWord(r.memoryPressure)
            thermal = Resources.thermalWord(r.thermal)
            buildCores = snap.buildCores
            ownCores = snap.ownCores
            // Says so when the CPU sample gave no answer in time (busyCores is then null)
            text = snap.machineText
            let m = r.minute
            busyCoresAvg = m?.avg
            busyCoresPeak = m?.peak
            cpuSamples = m?.samples ?? 0
            cpuSeconds = m?.seconds ?? 0
            cpuNearFull = r.cpuNearFull
            efficiencyCores = r.efficiencyCores
            busyEfficiencyCores = r.busyEfficiency
            busyEfficiencyAvg = m?.efficiencyAvg
            efficiencyFull = r.efficiencyFull
            notes = r.cpuNotes
        }
    }

    /// A job or a turn (xq run, xq take, the MCP tool take). Also what the MCP tools that change a job return
    public struct JobInfo: Codable, Equatable, Sendable {
        public var id: Int
        public var label: String
        /// The folder's name
        public var project: String
        public var folder: String
        /// The command line ("" for a turn)
        public var command: String
        /// "running" or "waiting"
        public var phase: String
        /// The UDIDs of the simulators it holds or will hold
        public var simulators: [String]
        public var solo: Bool
        public var created: Date
        /// How long it waited (until now while it waits)
        public var waitedSeconds: Int
        public var started: Date?
        public var runningSeconds: Int?
        /// The pid of its xq run (a job with a command)
        public var xqRunPid: Int?
        /// A running turn: the shell or agent that holds it
        public var ownerPid: Int?
        /// A waiting turn: the process that waits for it
        public var waiterPid: Int?
        /// true for a turn without a command
        public var take: Bool?
        /// true for a turn taken with the MCP tool take
        public var agentTake: Bool?
        /// The pids of the xq run processes inside an agent's turn
        public var inside: [Int]?
        /// A turn's time limit
        public var until: Date?
        /// "Xcode 27.0 (Xcode-beta.app)"
        public var xcode: String?
        /// true with --sim all
        public var allSimulators: Bool?
        public var notes: [Note]?
        public var usage: Usage?
        /// An admit or a hold
        public var decision: Decision?
        /// The simulator loans it uses (State.uses): part of this job, not one more piece of work
        public var loans: [Loan]?

        public init(_ j: Job, now: Date = Date()) {
            id = j.id
            label = j.label
            project = j.project
            folder = j.cwd
            command = Format.command(j.argv)
            phase = j.phase.rawValue
            simulators = j.sims
            solo = j.solo
            created = j.created
            waitedSeconds = Int((j.started ?? now).timeIntervalSince(j.created))
            started = j.started
            runningSeconds = j.started.map { Int(now.timeIntervalSince($0)) }
            // A running take's pid is its owner (a shell or the agent); a waiting one's is the process that waits for it
            if !j.isTake { xqRunPid = Int(j.wrapperPid) } else if j.phase == .running { ownerPid = Int(j.wrapperPid) } else { waiterPid = Int(j.wrapperPid) }
            if j.isTake {
                take = true
                if j.agentTake { agentTake = true }
                if !j.inside.isEmpty { inside = j.inside.map(Int.init) }
                until = j.until
            }
            xcode = j.xcode?.short
            if j.allSims { allSimulators = true }
            if !j.notes.isEmpty { notes = j.notes.map { Note(kind: $0.kind, text: $0.text) } }
            if let u = j.usage, u.samples > 0 { usage = Usage(cores: u.cores, gb: u.gb, avgCores: u.avgCores, peakGB: u.peakGB) }
            decision = j.decision.map(Decision.init)
        }

        /// As status lists it: with the simulator loans it uses (Snapshot.loans(of:))
        public init(_ j: Job, in snap: Snapshot, now: Date = Date()) {
            self.init(j, now: now)
            let used = snap.loans(of: j)
            if !used.isEmpty { loans = used.map(Loan.init) }
        }
    }

    /// A waiting job: the job's fields, its place in the queue and why it waits
    public struct WaitingJob: Codable, Equatable, Sendable {
        public var job: JobInfo
        /// 1 for the head of the queue
        public var position: Int
        /// Why it waits: the head's own reason, or the head waiting ahead of it. null when it starts at its next check
        public var blocker: Blocker?

        enum CodingKeys: String, CodingKey { case position, blocker }

        public init(job: JobInfo, position: Int, blocker: Blocker?) {
            self.job = job
            self.position = position
            self.blocker = blocker
        }

        // In the JSON the job's fields sit next to position and blocker, in one object
        public init(from decoder: any Decoder) throws {
            job = try JobInfo(from: decoder)
            let c = try decoder.container(keyedBy: CodingKeys.self)
            position = try c.decode(Int.self, forKey: .position)
            blocker = try c.decodeIfPresent(Blocker.self, forKey: .blocker)
        }

        public func encode(to encoder: any Encoder) throws {
            try job.encode(to: encoder)
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(position, forKey: .position)
            try c.encode(blocker, forKey: .blocker)
        }
    }

    public struct Note: Codable, Equatable, Sendable {
        /// simUnknown, simHeld, …
        public var kind: String
        public var text: String
    }

    public struct Usage: Codable, Equatable, Sendable {
        public var cores: Double
        public var gb: Double
        public var avgCores: Double
        public var peakGB: Double
    }

    public struct Decision: Codable, Equatable, Sendable {
        /// "admit" or "hold"
        public var kind: String
        @ExplicitNull public var reason: String?
        /// Who decided: "xq admit", "menu", "MCP", …
        public var by: String
        public var at: Date
        /// As xq status says it: "admitted (MCP): small job"
        public var text: String

        init(_ d: Job.Decision) {
            kind = d.kind.rawValue
            reason = d.reason
            by = d.by
            at = d.at
            text = d.text
        }
    }

    /// A simulator loan, on the job that uses it
    public struct Loan: Codable, Equatable, Sendable {
        /// The number of the xq sim take or sim_take (missing for a loan from an older version)
        public var id: Int?
        public var label: String
        public var name: String
        public var udid: String

        init(_ l: Lease) {
            id = l.id
            label = l.label
            name = l.name
            udid = l.udid
        }
    }

    /// Why a job or a wait for a simulator waits
    public struct Blocker: Codable, Equatable, Sendable {
        /// ahead, full, solo, sameProject, ramp, resources, simLeased, policy, held, booted, awaitingAgent, simulator, …
        public var kind: String
        public var text: String
        /// Whether an admit would let it past (it waits only for room)
        public var admitWouldHelp: Bool

        public init(kind: String, text: String, admitWouldHelp: Bool) {
            self.kind = kind
            self.text = text
            self.admitWouldHelp = admitWouldHelp
        }

        init(_ b: Scheduler.Blocker, job: Job) {
            self.init(kind: b.kind, text: b.text, admitWouldHelp: b.waitsForRoom(job) && !job.admitted)
        }
    }

    public struct SimRef: Codable, Equatable, Sendable {
        public var name: String
        public var udid: String
    }

    /// A wait to borrow a simulator (xq sim take, the MCP tool sim_take)
    public struct SimWaitInfo: Codable, Equatable, Sendable {
        public var id: Int
        public var label: String
        public var since: Date
        public var waitedSeconds: Int
        public var simulator: SimRef
        /// Its place in the simulator's line
        public var position: Int
        /// Why it waits, as sim_take says it. Left out when it is lent at its next check
        public var blocker: Blocker?
        public var admitted: Bool?
        /// true for a wait of the MCP tool sim_take
        public var agent: Bool?
        /// Its admit, if it has one
        public var decision: Decision?

        public init(_ w: SimWait, in snap: Snapshot, now: Date = Date()) {
            id = w.id
            label = w.label
            since = w.since
            waitedSeconds = Int(now.timeIntervalSince(w.since))
            simulator = SimRef(name: w.name, udid: w.udid)
            position = Lending.place(of: w, in: snap.state).place
            if let why = snap.simWaitSteps[w.id]?.why {
                blocker = Blocker(kind: why.kind, text: why.text, admitWouldHelp: snap.simWaitNeedsRoom(w))
            }
            if w.admitted { admitted = true }
            if w.agent { agent = true }
            decision = w.decision.map(Decision.init)
        }
    }

    /// A simulator loan that no job uses
    public struct OwnLoan: Codable, Equatable, Sendable {
        /// The number of the xq sim take or sim_take (missing for a loan from an older version)
        public var id: Int?
        public var label: String
        public var simulator: SimRef
        public var since: Date
        /// How long it has been lent
        public var seconds: Int
        /// When it is treated as given back, and how long until then
        public var until: Date?
        public var endsInSeconds: Int?
        /// Given back once this process exits
        public var ownerPid: Int?
        /// true when it was borrowed with sim_take
        public var agent: Bool?

        init(_ l: Lease, now: Date = Date()) {
            id = l.id
            label = l.label
            simulator = SimRef(name: l.name, udid: l.udid)
            since = l.since
            seconds = max(0, Int(now.timeIntervalSince(l.since)))
            until = l.until
            endsInSeconds = l.until.map { max(0, Int($0.timeIntervalSince(now))) }
            ownerPid = l.ownerPid.map(Int.init)
            if l.agent { agent = true }
        }
    }

    /// A watched program running outside xq
    public struct Outside: Codable, Equatable, Sendable {
        public var pid: Int
        public var name: String
        public var seconds: Int
        public var command: String

        init(_ p: Proc) {
            pid = Int(p.pid)
            name = p.displayName
            seconds = p.elapsed
            command = p.args
        }
    }

    public struct SimInfo: Codable, Equatable, Sendable {
        public var name: String
        /// "iOS 27.0"
        public var os: String
        public var udid: String
        public var booted: Bool
        /// As the simulator's line in xq status says it, after the name and UDID
        public var status: String
        public var lease: LeaseInfo?
        /// A program outside xq that uses it
        public var usedOutsideXq: OutsideUser?
        /// Who waits for it, in order
        public var waiting: [SimWaitInfo]?

        public init(_ s: Sim, in snap: Snapshot, now: Date = Date()) {
            name = s.name
            os = s.os
            udid = s.udid
            booted = s.booted
            let line = Format.simLine(s, in: snap)
            status = line.range(of: "  ").map { String(line[$0.upperBound...]) } ?? line
            if let l = snap.lease(s.udid) {
                lease = LeaseInfo(l, usedBy: snap.users(of: l).map(\.id))
            } else if let p = snap.simUsers[s.udid] {
                usedOutsideXq = OutsideUser(pid: Int(p.pid), name: p.displayName)
            }
            let waits = Lending.line(for: s.udid, in: snap.state)
            if !waits.isEmpty { waiting = waits.map { SimWaitInfo($0, in: snap, now: now) } }
        }
    }

    public struct OutsideUser: Codable, Equatable, Sendable {
        public var pid: Int
        public var name: String
    }

    /// Who has a simulator
    public struct LeaseInfo: Codable, Equatable, Sendable {
        public var label: String
        public var since: Date
        /// The job that borrowed it with --sim
        public var job: Int?
        public var until: Date?
        public var ownerPid: Int?
        /// The number of an xq sim take or sim_take
        public var id: Int?
        /// true when it was borrowed with sim_take
        public var agent: Bool?
        /// The jobs that use this loan: it is part of them, not a piece of work of its own
        public var usedBy: [Int]?

        init(_ l: Lease, usedBy users: [Int]) {
            label = l.label
            since = l.since
            job = l.jobId
            until = l.until
            ownerPid = l.ownerPid.map(Int.init)
            id = l.id
            if l.agent { agent = true }
            if !users.isEmpty { usedBy = users }
        }
    }

    /// A finished job (xq history)
    public struct DoneInfo: Codable, Equatable, Sendable {
        public var id: Int
        public var label: String
        public var project: String
        /// "succeeded", "failed (65)", "cancelled", "xq run died", "ran out of time"
        public var result: String
        /// The exit status (null when it was cancelled)
        @ExplicitNull public var exitStatus: Int?
        public var started: Date?
        public var ended: Date
        public var seconds: Int?
        public var xcode: String?
        public var avgCores: Double?
        public var peakGB: Double?
        /// The policy that let it in
        public var policy: String?

        public init(_ d: Done) {
            id = d.id
            label = d.label
            project = d.project
            result = Format.status(d.status)
            exitStatus = d.status.map(Int.init)
            started = d.started
            ended = d.ended
            seconds = d.started.map { Int(d.ended.timeIntervalSince($0)) }
            xcode = d.xcode
            avgCores = d.avgCores
            peakGB = d.peakGB
            policy = d.policy
        }
    }

    // MARK: Encoding

    /// Dates as ISO 8601 (2026-12-12T09:30:00Z), keys sorted so that the output is stable
    public static func encoder(pretty: Bool = false) -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// The JSON text of a report, as xq writes it to stdout
    public static func text(_ value: some Encodable) throws -> String {
        String(decoding: try encoder(pretty: true).encode(value), as: UTF8.self)
    }

    /// The JSON as a plain object (for the MCP tools' answers)
    static func object(_ value: some Encodable) -> [String: Any] {
        guard let data = try? encoder().encode(value),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return o
    }
}

/// xq history --json and the MCP tool history: finished jobs, oldest first
public struct HistoryReport: Codable, Equatable, Sendable {
    public var schema = StatusReport.schemaVersion
    public var version = XQVersion.current
    public var jobs: [StatusReport.DoneInfo]

    public init(_ state: State, count: Int) {
        jobs = state.history.suffix(max(0, count)).map(StatusReport.DoneInfo.init)
    }
}

/// xq sim list --json and the MCP tool sim_list: every simulator, and the limit on booted ones
public struct SimListReport: Codable, Equatable, Sendable {
    public var schema = StatusReport.schemaVersion
    public var version = XQVersion.current
    public var simulators: [StatusReport.SimInfo]
    /// maxBootedSimulators (null for no limit)
    @ExplicitNull public var maxBooted: Int?
    /// How many are booted now
    public var booted: Int
    /// As in StatusReport: what gave no answer in time, and when the kept list of simulators was made
    public var late: [String]
    public var simulatorsAsOf: Date?

    public init(_ snap: Snapshot, now: Date = Date()) {
        simulators = snap.sims.map { StatusReport.SimInfo($0, in: snap, now: now) }
        maxBooted = snap.config.maxBootedSimulators
        booted = snap.sims.filter(\.booted).count
        late = snap.late.map(\.rawValue).sorted()
        simulatorsAsOf = snap.simsAsOf
    }
}

/// An optional that is written as null instead of being left out, for keys that are always there
@propertyWrapper
public struct ExplicitNull<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var wrappedValue: Value?

    public init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        wrappedValue = c.decodeNil() ? nil : try c.decode(Value.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        if let v = wrappedValue { try c.encode(v) } else { try c.encodeNil() }
    }
}

extension KeyedDecodingContainer {
    /// A missing key reads as nil, as for a plain optional
    public func decode<V>(_ type: ExplicitNull<V>.Type, forKey key: Key) throws -> ExplicitNull<V> {
        try decodeIfPresent(type, forKey: key) ?? ExplicitNull(wrappedValue: nil)
    }
}
