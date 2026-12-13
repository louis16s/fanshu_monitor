import Darwin
import Foundation
import OSLog
import IOKit

nonisolated final class CPUSampler: MonitorSampler {
    var kind: MonitorKind { .cpu }

    typealias LoadReading = (info: host_cpu_load_info, coreCount: Int)

    private var previousCPUInfo: LoadReading?
    private var previousLoadSampleTime: UInt64?
    static let minimumLoadWindow: UInt64 = 200_000_000
    private static let maximumForegroundLoadWindow: UInt64 = 1_200_000_000
    private let uptime: () -> UInt64
    private let readCPULoad: (() -> LoadReading?)?
    private let temperatures: CPUBackgroundTemperature
    private var failureLogThrottle = SamplerFailureLogThrottle()
    private var lastKnownTemperature: String?
    private let hostPort = mach_host_self()
    init(
        uptime: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        readCPULoad: (() -> LoadReading?)? = nil,
        temperatures: CPUBackgroundTemperature = CPUBackgroundTemperature()
    ) {
        self.uptime = uptime
        self.readCPULoad = readCPULoad
        self.temperatures = temperatures
    }

    deinit {
        mach_port_deallocate(mach_task_self_, hostPort)
    }

    func sample(previous: MonitorModule?, context: MonitorSamplingContext) -> MonitorModule {
        let now = uptime()
        if let baseline = previousLoadSampleTime,
           now >= baseline, now - baseline < Self.minimumLoadWindow {
            // Keep the existing baseline across an immediate reopen or
            // overlapping trigger; tiny tick deltas make percentages jitter.
            return previous ?? MonitorModule.placeholder(kind: .cpu)
        }
        guard let reading = readCPULoad.map({ $0() }) ?? hostCPULoadInfo() else {
            return previous ?? MonitorModule.placeholder(kind: .cpu)
        }
        let info = reading.info
        let baseline = previousCPUInfo
        let baselineTime = previousLoadSampleTime
        let metrics: [MonitorMetric]
        let total: Double
        let temperature = Self.retainedTemperatureText(
            context.includes("temperature")
                ? temperatures.cachedTemperature(refresh: context.shouldCollectExpensiveMetric("temperature"))
                : nil,
            previous: previous,
            lastKnown: lastKnownTemperature
        )
        if temperature != "--" {
            lastKnownTemperature = temperature
        }

        if let baseline, let baselineTime, baseline.coreCount == reading.coreCount,
           !Self.needsForegroundBaseline(from: baselineTime, to: now, panelVisible: context.panelVisible) {
            let previousCPUInfo = baseline.info
            let userDiff = Double(info.cpu_ticks.0 &- previousCPUInfo.cpu_ticks.0)
            let systemDiff = Double(info.cpu_ticks.1 &- previousCPUInfo.cpu_ticks.1)
            let idleDiff = Double(info.cpu_ticks.2 &- previousCPUInfo.cpu_ticks.2)
            let niceDiff = Double(info.cpu_ticks.3 &- previousCPUInfo.cpu_ticks.3)
            let all = userDiff + systemDiff + idleDiff + niceDiff
            guard all > 0 else { return previous ?? MonitorModule.placeholder(kind: .cpu) }

            let system = all > 0 ? (systemDiff / all) * 100 : 0
            let user = all > 0 ? ((userDiff + niceDiff) / all) * 100 : 0
            let idle = all > 0 ? (idleDiff / all) * 100 : 100
            total = min(100, max(0, system + user))
            var currentMetrics = [
                MonitorMetric(name: "system", value: percent(system)),
                MonitorMetric(name: "user", value: percent(user)),
                MonitorMetric(name: "idle", value: percent(idle))
            ]
            if context.includes("temperature") {
                currentMetrics.append(MonitorMetric(name: "temperature", value: temperature))
            }
            metrics = currentMetrics
        } else {
            previousCPUInfo = reading
            previousLoadSampleTime = now
            return previous ?? MonitorModule.placeholder(kind: .cpu)
        }

        previousCPUInfo = reading
        previousLoadSampleTime = now

        return MonitorModule(
            kind: .cpu,
            value: total,
            summary: percent(total),
            metrics: metrics,
            samples: seedSamples(total)
        )
    }

    static func needsForegroundBaseline(from baseline: UInt64, to now: UInt64, panelVisible: Bool) -> Bool {
        now < baseline || (panelVisible && now - baseline > maximumForegroundLoadWindow)
    }

    private func hostCPULoadInfo() -> LoadReading? {
        // HOST_CPU_LOAD_INFO can return the same cached response for several
        // hundred milliseconds. PROCESSOR_CPU_LOAD_INFO remains fresh at the
        // foreground cadence, and a single Mach call supplies every core.
        var cores: natural_t = 0
        var counters: processor_info_array_t?
        var count: mach_msg_type_number_t = 0
        let result = host_processor_info(hostPort, PROCESSOR_CPU_LOAD_INFO, &cores, &counters, &count)
        guard result == KERN_SUCCESS, let counters else {
            if failureLogThrottle.shouldLog(at: Date()) {
                AppLogger.sampler.error("host_processor_info failed with result: \(result)")
            }
            return nil
        }
        defer {
            vm_deallocate(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: counters)),
                vm_size_t(count) * vm_size_t(MemoryLayout<integer_t>.stride)
            )
        }
        guard let aggregate = Self.aggregateCoreTicks(
            UnsafeBufferPointer(start: counters, count: Int(count)), cores: Int(cores)
        ) else { return nil }
        return (aggregate, Int(cores))
    }

    static func aggregateCoreTicks(
        _ counters: UnsafeBufferPointer<integer_t>, cores: Int
    ) -> host_cpu_load_info? {
        let stride = Int(CPU_STATE_MAX)
        guard cores > 0, counters.count.isMultiple(of: stride),
              counters.count / stride == cores else { return nil }

        var totals = host_cpu_load_info()
        for i in Swift.stride(from: 0, to: counters.count, by: stride) {
            // Keep the aggregate modulo UInt32, like Mach's single total.
            // Delta arithmetic in sample() already handles a single wrap.
            totals.cpu_ticks.0 &+= UInt32(bitPattern: counters[i + Int(CPU_STATE_USER)])
            totals.cpu_ticks.1 &+= UInt32(bitPattern: counters[i + Int(CPU_STATE_SYSTEM)])
            totals.cpu_ticks.2 &+= UInt32(bitPattern: counters[i + Int(CPU_STATE_IDLE)])
            totals.cpu_ticks.3 &+= UInt32(bitPattern: counters[i + Int(CPU_STATE_NICE)])
        }
        return totals
    }

    static func temperatureText(_ value: Double?, previous: MonitorModule?) -> String {
        if let value, value.isFinite, value > 0 {
            return "\(String(format: "%.0f", value))°C"
        }
        return validTemperatureText(previous?.metrics.first(where: { $0.name == "temperature" })?.value) ?? "--"
    }

    static func retainedTemperatureText(
        _ value: Double?,
        previous: MonitorModule?,
        lastKnown: String?
    ) -> String {
        if let value, value.isFinite, value > 0 {
            return "\(String(format: "%.0f", value))°C"
        }
        return validTemperatureText(previous?.metrics.first(where: { $0.name == "temperature" })?.value)
            ?? validTemperatureText(lastKnown)
            ?? "--"
    }

    private static func validTemperatureText(_ text: String?) -> String? {
        guard let text, text.hasSuffix("°C"),
              let value = Double(text.dropLast(2)), value.isFinite, value > 0 else {
            return nil
        }
        return text
    }
}


// SMC sensor I/O never holds the lock used by the load sampler. Only the
// cache metadata crosses threads; the device connection stays on one queue.
nonisolated final class CPUBackgroundTemperature: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.fanshu.monitor.cpu.temperature", qos: .utility)
    private let lock = NSLock()
    private let read: () -> Double?
    private var cached: Double?
    private var lastRequest: UInt64?
    private var inFlight = false

    init(read: (() -> Double?)? = nil) {
        if let read {
            self.read = read
        } else {
            let source = SMCTemperatureCache()
            self.read = { source.temperature() }
        }
    }

    func cachedTemperature(refresh: Bool) -> Double? {
        let now = DispatchTime.now().uptimeNanoseconds
        let (value, shouldRefresh) = lock.withLock {
            let due = lastRequest.map { now >= $0 && now - $0 >= 3_000_000_000 } ?? true
            let request = refresh && !inFlight && due
            if request {
                lastRequest = now
                inFlight = true
            }
            return (cached, request)
        }
        if shouldRefresh {
            queue.async { [self] in
                let next = read()
                lock.withLock {
                    if let next, next.isFinite, next > 0 { cached = next }
                    inFlight = false
                }
            }
        }
        return value
    }
}
