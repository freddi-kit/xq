import Darwin
import Foundation
import IOKit

/// Machine state (used to decide whether to admit one more job)
public struct Resources: Equatable, Sendable {
    /// Number of cores
    public var cores: Int
    /// 1-minute load average
    public var load1: Double
    /// Memory available right away (GB: free, inactive, purgeable, speculative)
    public var availableGB: Double
    public var totalGB: Double
    /// 0 nominal, 1 fair, 2 serious, 3 critical (ProcessInfo.ThermalState)
    public var thermal: Int
    /// Cores actually in use (CPU time measured over a short interval; only from measured(). Otherwise the 1-minute load is used).
    /// The 1-minute load is inflated by idle waiting processes inside simulators (it can reach 200 with half the CPU free)
    public var busyCores: Double?
    /// macOS memory pressure (kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical)
    public var memoryPressure = 1
    /// Number of efficiency cores (Apple silicon). nil on a Mac with one kind of core (Intel), or when it is not known
    public var efficiencyCores: Int?
    /// Efficiency cores in use, from the same sample as busyCores (nil when efficiencyCores is nil or nothing was sampled)
    public var busyEfficiency: Double?
    /// The last minute of CPU samples, this one included (CPUHistory). nil when the CPU was not sampled
    public var minute: CPUMinute?

    public init(cores: Int, load1: Double, availableGB: Double, totalGB: Double, thermal: Int, busyCores: Double? = nil) {
        self.cores = cores
        self.load1 = load1
        self.availableGB = availableGB
        self.totalGB = totalGB
        self.thermal = thermal
        self.busyCores = busyCores
    }

    /// Cores in use: the measured value, otherwise the 1-minute load
    public var busy: Double { busyCores ?? load1 }

    /// Current state plus cores in use, computed from the CPU time used during interval
    public static func measured(over interval: Duration = .milliseconds(500)) async -> Resources {
        #if DEBUG
        if let fake = FakeCPU.resources() { return fake }
        #endif
        let a = Ticks.now()
        try? await Task.sleep(for: interval)
        var r = current()
        if let a, let b = Ticks.now() { r.apply(b.since(a)) }
        return r
    }

    /// Fills busyCores and busyEfficiency from the CPU time used over an interval
    mutating func apply(_ used: Ticks.Used) {
        if let busy = used.busy { busyCores = Double(cores) * busy }
        if let e = efficiencyCores, let busy = used.efficiency { busyEfficiency = Double(e) * busy }
    }

    /// The machine plus what the last minute of samples says (CPUHistory): records this sample, and reads the others.
    /// Every caller that samples the CPU goes through here, so that every xq on the Mac adds to the same history
    public static func sampled(now: Date = Date()) async -> Resources {
        CPUHistory.keep(await measured(), now: now)
    }

    /// CPU time used so far (PROCESSOR_CPU_LOAD_INFO: user + system + nice, and the total), summed over every core and
    /// over the efficiency cores alone. Not HOST_CPU_LOAD_INFO: the kernel refreshes that copy only now and then, and on
    /// a very busy Mac it could stay the same across the whole sample, which left the CPU value empty
    public struct Ticks: Equatable, Sendable {
        public var busy: UInt64
        public var total: UInt64
        /// The same for the efficiency cores (zero when there are none, or they are not known)
        public var efficiencyBusy: UInt64 = 0
        public var efficiencyTotal: UInt64 = 0

        /// The share of the CPU time used between two readings (0 to 1), for all cores and for the efficiency cores.
        /// nil where no time passed, or the counters went back (a restart)
        public struct Used: Equatable, Sendable {
            public var busy: Double?
            public var efficiency: Double?
        }

        public func since(_ a: Ticks) -> Used {
            func share(_ busy: UInt64, _ total: UInt64, _ busy0: UInt64, _ total0: UInt64) -> Double? {
                guard total > total0, busy >= busy0 else { return nil }
                return min(1, Double(busy - busy0) / Double(total - total0))
            }
            return Used(busy: share(busy, total, a.busy, a.total),
                        efficiency: share(efficiencyBusy, efficiencyTotal, a.efficiencyBusy, a.efficiencyTotal))
        }

        public static func now() -> Ticks? {
            var cpus: natural_t = 0
            var info: processor_info_array_t?
            var count: mach_msg_type_number_t = 0
            guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &cpus, &info, &count) == KERN_SUCCESS, let info else { return nil }
            defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(count) * MemoryLayout<integer_t>.stride)) }
            let efficiency = Cores.efficiency ?? []
            var t = Ticks(busy: 0, total: 0)
            let states = Int(CPU_STATE_MAX)
            for cpu in 0..<Int(cpus) {
                let tick = { (state: Int32) in UInt64(UInt32(bitPattern: info[cpu * states + Int(state)])) }
                let busy = tick(CPU_STATE_USER) + tick(CPU_STATE_SYSTEM) + tick(CPU_STATE_NICE)
                let total = busy + tick(CPU_STATE_IDLE)
                t.busy += busy
                t.total += total
                if efficiency.contains(cpu) {
                    t.efficiencyBusy += busy
                    t.efficiencyTotal += total
                }
            }
            return t
        }
    }

    /// Which cores are efficiency cores. Apple silicon has two kinds (hw.nperflevels 2): the device tree names each
    /// core's cluster type, E or P, and the number of E cores must match hw.perflevel1.logicalcpu. An Intel Mac has one
    /// kind (hw.nperflevels 1, or no such key), and then there is nothing to show apart
    public enum Cores {
        /// The numbers of the efficiency cores, as host_processor_info counts them. nil: one kind, or not known
        public static let efficiency: Set<Int>? = find()

        static func sysctl(_ name: String) -> Int? {
            var v: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int(v) : nil
        }

        static func find() -> Set<Int>? {
            guard let levels = sysctl("hw.nperflevels"), levels >= 2, let count = sysctl("hw.perflevel\(levels - 1).logicalcpu"),
                  let cpus = sysctl("hw.ncpu") else { return nil }
            var types: [Int: String] = [:]
            for i in 0..<cpus {
                let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus/cpu\(i)")
                guard entry != 0 else { return nil }
                defer { IOObjectRelease(entry) }
                func property(_ key: String) -> Any? {
                    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                // "E" or "P", as bytes ending in a zero
                guard let type = property("cluster-type") as? Data else { return nil }
                // The core's number for host_processor_info; the name's number when the tree has no logical-cpu-id
                let id = (property("logical-cpu-id") as? NSNumber)?.intValue ?? i
                types[id] = String(decoding: type.prefix { $0 != 0 }, as: UTF8.self)
            }
            return efficiency(types, expected: count)
        }

        /// The efficiency cores among the cluster types by core number, if they are as many as hw.perflevel1 says
        static func efficiency(_ types: [Int: String], expected: Int) -> Set<Int>? {
            let e = Set(types.filter { $0.value == "E" }.keys)
            return e.count == expected && expected > 0 ? e : nil
        }
    }

    public static func current() -> Resources {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        let info = ProcessInfo.processInfo
        var r = Resources(cores: info.activeProcessorCount, load1: loads[0], availableGB: availableMemoryGB(),
                          totalGB: Double(info.physicalMemory) / 1_073_741_824, thermal: info.thermalState.rawValue)
        r.memoryPressure = pressureLevel()
        r.efficiencyCores = Cores.efficiency?.count
        return r
    }

    static func pressureLevel() -> Int {
        var v: Int32 = 1
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &v, &size, nil, 0) == 0 ? Int(v) : 1
    }

    public static func pressureWord(_ p: Int) -> String {
        switch p {
        case ...1: "normal"
        case 2: "warning"
        default: "critical"
        }
    }

    static func availableMemoryGB() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return 0 }
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count) + UInt64(stats.speculative_count)
        return Double(pages) * Double(getpagesize()) / 1_073_741_824
    }

    public static func thermalWord(_ t: Int) -> String {
        switch t {
        case 0: "normal"
        case 1: "warm"
        case 2: "hot"
        default: "very hot"
        }
    }

    /// The machine line: the CPU as measured, then memory and heat. The load average is left out: idle processes in
    /// booted simulators inflate it, and xq does not decide by it (it stays in the JSON and the policy ctx as load1)
    public var text: String { text(cpu: cpuText ?? "CPU not measured") }

    /// The machine line with cpu in place of the measured CPU (such as "CPU unknown (took too long)")
    public func text(cpu: String) -> String {
        cpu + String(format: ", %.1f/%.0f GB free, memory pressure %@, thermal %@", availableGB, totalGB,
                     Self.pressureWord(memoryPressure), Self.thermalWord(thermal))
    }

    /// "CPU 6.6/10 cores in use now, 9.4 avg over 1 min (peak 10.0, 14 samples over 58 sec)"; nil when not sampled
    public var cpuText: String? {
        guard let busy = busyCores else { return nil }
        let now = String(format: "CPU %.1f/%d cores in use", busy, cores)
        guard let m = minute else { return now }
        if m.samples <= 1 { return now + " (one sample: no others from the last minute)" }
        return now + String(format: " now, %.1f avg over 1 min (peak %.1f, %d samples over %@)", m.avg, m.peak, m.samples,
                            Format.duration(Int(m.seconds.rounded())))
    }

    /// The CPU has been near full for the last minute: samples reach back far enough, and their average is near all cores
    public var cpuNearFull: Bool {
        guard let m = minute, m.covers else { return false }
        return m.avg >= CPUMinute.nearFull * Double(cores)
    }

    /// The efficiency cores have been near full for the last minute (whatever the other cores do)
    public var efficiencyFull: Bool {
        guard let m = minute, m.covers, let e = efficiencyCores, let avg = m.efficiencyAvg else { return false }
        return avg >= CPUMinute.nearFull * Double(e)
    }

    /// Facts about the last minute of CPU, one line each, for xq status and explain. They say what was measured, not
    /// what to do. The load average is left out, as on the machine line (docs/configuration.md)
    public var cpuNotes: [String] {
        var notes: [String] = []
        if cpuNearFull, let m = minute {
            notes.append(String(format: "warning: CPU near full for the last minute: %.1f/%d cores in use on average", m.avg, cores))
        }
        if efficiencyFull, let m = minute, let e = efficiencyCores, let avg = m.efficiencyAvg {
            let others = max(0, m.avg - avg)
            notes.append(String(format: "E-cores full for the last minute: %.1f/%d efficiency cores in use on average "
                                + "(the other cores: %.1f/%d)", avg, e, others, cores - e))
        }
        return notes
    }

}
