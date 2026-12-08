import Darwin
import Foundation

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
        let a = cpuTicks()
        try? await Task.sleep(for: interval)
        var r = current()
        if let a, let b = cpuTicks() {
            let total = b.total &- a.total
            if total > 0 { r.busyCores = Double(r.cores) * Double(b.busy &- a.busy) / Double(total) }
        }
        return r
    }

    /// CPU time of the whole machine (user + system + nice, and the total). HOST_CPU_LOAD_INFO
    static func cpuTicks() -> (busy: UInt64, total: UInt64)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard r == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        return (busy, busy + UInt64(t.2))
    }

    /// Load per core
    public var loadPerCore: Double { load1 / Double(max(1, cores)) }

    public static func current() -> Resources {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        let info = ProcessInfo.processInfo
        var r = Resources(cores: info.activeProcessorCount, load1: loads[0], availableGB: availableMemoryGB(),
                          totalGB: Double(info.physicalMemory) / 1_073_741_824, thermal: info.thermalState.rawValue)
        r.memoryPressure = pressureLevel()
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

    public var text: String {
        let cpu = busyCores.map { String(format: "CPU %.1f/%d cores in use, ", $0, cores) } ?? ""
        return cpu + String(format: "load %.1f/%d cores (%.2f), %.1f/%.0f GB free, memory pressure %@, thermal %@", load1, cores, loadPerCore,
                            availableGB, totalGB, Self.pressureWord(memoryPressure), Self.thermalWord(thermal))
    }


}
