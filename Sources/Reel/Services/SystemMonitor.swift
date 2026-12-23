import Darwin
import Foundation
import IOKit

/// Root-free hardware readings for the statistics overlay: this process's CPU
/// time, the whole system's CPU load, GPU utilization (the same IOAccelerator
/// counter Activity Monitor graphs), memory footprint and thermal state.
/// Percentages come from deltas between consecutive `sample()` calls.
final class SystemMonitor: @unchecked Sendable {
    struct Sample: Equatable {
        /// Percent of one core (200 = two cores busy).
        var processCPU: Double = 0
        /// Percent of all cores together, 0…100.
        var systemCPU: Double = 0
        /// 0…100, nil when the GPU exposes no counter.
        var gpuUtilization: Double?
        var memoryFootprint: UInt64 = 0
        var thermalState: ProcessInfo.ThermalState = .nominal
        var coreCount: Int = ProcessInfo.processInfo.activeProcessorCount
    }

    private var lastProcessTime: UInt64?
    private var lastWallTime: UInt64?
    private var lastHostTicks: (busy: UInt64, total: UInt64)?
    private let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Readings and the deltas behind them are kept under one lock, so a monitor may be sampled from any thread.
    private let lock = NSLock()

    func sample() -> Sample { lock.withLock { takeSample() } }

    private func takeSample() -> Sample {
        var s = Sample()
        let now = mach_absolute_time()

        // Process CPU: user + system time since the last sample.
        var usage = rusage_info_current()
        let ok = withUnsafeMutablePointer(to: &usage) { pointer -> Int32 in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_CURRENT, $0) }
        }
        if ok == 0 {
            let cpu = usage.ri_user_time + usage.ri_system_time   // mach absolute units
            if let lastProcessTime, let lastWallTime, now > lastWallTime {
                s.processCPU = Double(cpu &- lastProcessTime) / Double(now &- lastWallTime) * 100
            }
            lastProcessTime = cpu
            s.memoryFootprint = usage.ri_phys_footprint
        }
        lastWallTime = now

        // System CPU from cumulative tick counters.
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        if result == KERN_SUCCESS {
            let ticks = load.cpu_ticks
            let user = UInt64(ticks.0), system = UInt64(ticks.1), idle = UInt64(ticks.2), nice = UInt64(ticks.3)
            let busy = user + system + nice
            let total = busy + idle
            if let last = lastHostTicks, total > last.total {
                s.systemCPU = Double(busy - last.busy) / Double(total - last.total) * 100
            }
            lastHostTicks = (busy, total)
        }

        s.gpuUtilization = Self.gpuUtilization()
        s.thermalState = ProcessInfo.processInfo.thermalState
        return s
    }

    /// `PerformanceStatistics` of every IOAccelerator: "Device Utilization %" on Apple silicon.
    static func gpuUtilization() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var best: Double?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            var unmanaged: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = unmanaged?.takeRetainedValue() as? [String: Any],
                  let perf = props["PerformanceStatistics"] as? [String: Any] else { continue }
            for key in ["Device Utilization %", "GPU Activity(%)", "Renderer Utilization %"] {
                if let value = (perf[key] as? NSNumber)?.doubleValue {
                    best = max(best ?? 0, min(100, value))
                }
            }
        }
        return best
    }
}

extension ProcessInfo.ThermalState {
    var label: String {
        switch self {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
