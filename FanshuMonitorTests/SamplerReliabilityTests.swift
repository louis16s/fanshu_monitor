import Darwin
import Foundation
import os
import Testing
@testable import FanshuMonitor

struct SamplerReliabilityTests {
    @Test func liveCPUAndMemoryWorkersProduceValidPercentages() async throws {
        let context = MonitorSamplingContext(enabledMetricIDs: [], panelVisible: false)
        let cpu = MonitorModuleSamplerWorker(kind: .cpu)
        let memory = MonitorModuleSamplerWorker(kind: .memory)
        _ = await cpu.sample(previous: nil, context: context)
        let memorySample = await memory.sample(previous: nil, context: context)
        var cpuSample: MonitorModule?
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(100))
            cpuSample = await cpu.sample(previous: nil, context: context)
            if let cpuSample, cpuSample.summary != "--" { break }
        }
        for candidate in [cpuSample, memorySample] {
            let sample = try #require(candidate)
            #expect(sample.summary != "--")
            #expect(sample.value.isFinite)
            #expect((0...100).contains(sample.value))
        }
    }

    @Test func samplerFailureLogsAreRateLimitedAndRecoverAfterTheInterval() {
        var throttle = SamplerFailureLogThrottle(minimumInterval: 60)
        let start = Date(timeIntervalSince1970: 1_000)

        let first = throttle.shouldLog(at: start)
        let early = throttle.shouldLog(at: start.addingTimeInterval(59.9))
        let boundary = throttle.shouldLog(at: start.addingTimeInterval(60))
        let clockMovedBack = throttle.shouldLog(at: start.addingTimeInterval(30))
        let nextBoundary = throttle.shouldLog(at: start.addingTimeInterval(120))

        #expect(first)
        #expect(!early)
        #expect(boundary)
        #expect(!clockMovedBack)
        #expect(nextBoundary)
    }

    @Test func temperaturesRetainPreviousOnInvalidRead() {
        var previous = MonitorModule.placeholder(kind: .cpu)
        previous.metrics = [MonitorMetric(name: "temperature", value: "55°C")]
        for value: Double? in [nil, 0, .nan, .infinity] {
            #expect(CPUSampler.temperatureText(value, previous: previous) == "55°C")
        }
        #expect(CPUSampler.temperatureText(60, previous: previous) == "60°C")
        #expect(CPUSampler.temperatureText(nil, previous: nil) == "--")
        previous.metrics = [MonitorMetric(name: "temperature", value: "0°C")]
        #expect(CPUSampler.temperatureText(nil, previous: previous) == "--")
        #expect(CPUSampler.retainedTemperatureText(nil, previous: nil, lastKnown: "55°C") == "55°C")
        #expect(CPUSampler.retainedTemperatureText(nil, previous: nil, lastKnown: "NaN°C") == "--")
    }

    @Test func cpuLoadCanUseCacheWhileTemperatureReadIsBlocked() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        let temp = CPUBackgroundTemperature(read: {
            reads.withLock { $0 += 1 }
            _ = release.wait(timeout: .now() + 3)
            return 54
        })
        defer { release.signal() }
        #expect(temp.cachedTemperature(refresh: false) == nil)
        #expect(reads.withLock { $0 } == 0)
        #expect(temp.cachedTemperature(refresh: true) == nil)
        for _ in 0..<200 {
            if reads.withLock({ $0 }) > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(reads.withLock { $0 } == 1)
        let clock = ContinuousClock()
        let start = clock.now
        #expect(temp.cachedTemperature(refresh: true) == nil)
        #expect(start.duration(to: clock.now) < .milliseconds(250))
        release.signal()
        for _ in 0..<100 {
            if temp.cachedTemperature(refresh: false) == 54 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(temp.cachedTemperature(refresh: false) == 54)
        #expect(reads.withLock { $0 } == 1)
    }

    @Test func foregroundCPUDoesNotUseAnOldBackgroundBaseline() {
        #expect(CPUSampler.needsForegroundBaseline(from: 0, to: 5_000_000_000, panelVisible: true))
        #expect(!CPUSampler.needsForegroundBaseline(from: 0, to: 5_000_000_000, panelVisible: false))
        #expect(!CPUSampler.needsForegroundBaseline(from: 0, to: 800_000_000, panelVisible: true))
        #expect(CPUSampler.needsForegroundBaseline(from: 10, to: 5, panelVisible: false))
    }

    @Test func foregroundCPULoadUsesFirstUsableShortWindowAndKeepsWarmValueOnReopen() {
        let context = MonitorSamplingContext(enabledMetricIDs: [], panelVisible: true)
        var time: UInt64 = 0
        var ticks: (UInt32, UInt32, UInt32, UInt32) = (100, 100, 100, 100)
        var reads = 0
        let sampler = CPUSampler(uptime: { time }, readCPULoad: {
            reads += 1
            return (host_cpu_load_info(cpu_ticks: ticks), 1)
        })
        let cold = sampler.sample(previous: nil, context: context)
        #expect(cold.summary == "--")
        time = 150_000_000
        ticks = (115, 100, 105, 100)
        #expect(sampler.sample(previous: cold, context: context) == cold)
        #expect(reads == 1)

        time = 350_000_000
        ticks = (125, 105, 170, 100)
        let first = sampler.sample(previous: cold, context: context)
        #expect(first.summary == "30%")

        time = 5_000_000_000
        ticks = (225, 205, 1_170, 100)
        #expect(sampler.sample(previous: first, context: context) == first)
        time = 5_350_000_000
        ticks = (285, 225, 1_190, 100)
        let second = sampler.sample(previous: first, context: context)
        #expect(second.summary == "80%")
    }

    @Test func foregroundCPUDoesNotPublishATinyOrStalledTickWindow() {
        let context = MonitorSamplingContext(enabledMetricIDs: [], panelVisible: true)
        var time: UInt64 = 0
        var ticks: (UInt32, UInt32, UInt32, UInt32) = (100, 100, 100, 100)
        let sampler = CPUSampler(uptime: { time }, readCPULoad: {
            (host_cpu_load_info(cpu_ticks: ticks), 1)
        })
        let cold = sampler.sample(previous: nil, context: context)
        time = 200_000_000
        #expect(sampler.sample(previous: cold, context: context) == cold)
        time = 350_000_000
        ticks = (110, 100, 190, 100)
        #expect(sampler.sample(previous: cold, context: context).summary == "10%")
    }

    @Test func rawPerCoreCPUCountersAggregateWithUnsignedWrapAndStrictShape() throws {
        let buffer: [integer_t] = [-1, 4, 10, 1, 2, 6, 20, 3]
        let summary = try #require(buffer.withUnsafeBufferPointer {
            CPUSampler.aggregateCoreTicks($0, cores: 2)
        })
        #expect(summary.cpu_ticks.0 == 1)
        #expect(summary.cpu_ticks.1 == 10)
        #expect(summary.cpu_ticks.2 == 30)
        #expect(summary.cpu_ticks.3 == 4)
        #expect(buffer.withUnsafeBufferPointer { CPUSampler.aggregateCoreTicks($0, cores: 3) } == nil)
    }

    @Test func processorCountChangeRebuildsInsteadOfPublishingARolloverSpike() {
        let context = MonitorSamplingContext(enabledMetricIDs: [], panelVisible: true)
        var time: UInt64 = 0
        var cores = 2
        var ticks: (UInt32, UInt32, UInt32, UInt32) = (100, 100, 100, 100)
        let sampler = CPUSampler(uptime: { time }, readCPULoad: {
            (host_cpu_load_info(cpu_ticks: ticks), cores)
        })
        let cold = sampler.sample(previous: nil, context: context)
        time = 350_000_000
        ticks = (150, 100, 150, 100)
        let first = sampler.sample(previous: cold, context: context)
        #expect(first.summary == "50%")

        time = 700_000_000
        cores = 1
        ticks = (10, 10, 10, 10)
        #expect(sampler.sample(previous: first, context: context) == first)

        time = 1_050_000_000
        ticks = (10, 20, 100, 10)
        #expect(sampler.sample(previous: first, context: context).summary == "10%")
    }

    @Test func gpuMissingDetailsAreUnknownAndZeroRemainsReal() {
        let context = MonitorSamplingContext(enabledMetricIDs: ["tiler"], panelVisible: true)
        let previous = MonitorModule.placeholder(kind: .gpu)
        let missing = GPUSampler(readGPU: {
            GPUReading(utilization: 10, renderUtilization: nil, tilerUtilization: nil, usedMemory: nil, allocatedMemory: nil)
        }).sample(previous: previous, context: context)
        #expect(missing.summary == "10%")
        #expect(missing.metrics.first { $0.name == "temperature" } == nil)
        for id: MetricID in ["gpu-memory", "allocated", "render", "tiler"] {
            #expect(missing.metrics.first { $0.name == id }?.value == "--")
        }
        let zero = GPUSampler(readGPU: {
            GPUReading(utilization: 0, renderUtilization: 0, tilerUtilization: 0, usedMemory: 0, allocatedMemory: 0)
        }).sample(previous: missing, context: context)
        #expect(zero.metrics.first { $0.name == "render" }?.value == "0%")
        let placeholder = GPUSampler(readGPU: {
            GPUReading(utilization: 10, renderUtilization: nil, tilerUtilization: nil, usedMemory: nil, allocatedMemory: nil)
        }).sample(previous: .placeholder(kind: .gpu), context: context)
        #expect(placeholder.summary == "10%")
        #expect(placeholder.metrics.first { $0.name == "render" }?.value == "--")
        var reading = GPUReading(utilization: 0, renderUtilization: 0, tilerUtilization: 0, usedMemory: 0, allocatedMemory: 0)
        let sampler = GPUSampler(readGPU: { reading })
        let realZero = sampler.sample(previous: nil, context: context)
        reading = GPUReading(utilization: 10, renderUtilization: nil, tilerUtilization: nil, usedMemory: nil, allocatedMemory: nil)
        let retained = sampler.sample(previous: realZero, context: context)
        #expect(retained.metrics.first { $0.name == "render" }?.value == "0%")
        let recreated = GPUSampler(readGPU: { reading })
            .sample(previous: realZero, context: context)
        #expect(recreated.metrics.first { $0.name == "render" }?.value == "0%")
    }

    @Test func gpuNonFiniteDetailsRetainLastValidValuesWithoutFormattingCrashes() {
        let context = MonitorSamplingContext(enabledMetricIDs: ["tiler"], panelVisible: true)
        var reading = GPUReading(
            utilization: 50,
            renderUtilization: 24,
            tilerUtilization: 12,
            usedMemory: 1_024,
            allocatedMemory: 4_096
        )
        let sampler = GPUSampler(readGPU: { reading })
        let valid = sampler.sample(previous: nil, context: context)
        let validMemory = valid.metrics.first { $0.name == "gpu-memory" }?.value
        let validAllocated = valid.metrics.first { $0.name == "allocated" }?.value
        reading = GPUReading(
            utilization: 55,
            renderUtilization: .nan,
            tilerUtilization: .infinity,
            usedMemory: .nan,
            allocatedMemory: -.infinity
        )

        let afterInvalidDetails = sampler.sample(previous: valid, context: context)
        #expect(afterInvalidDetails.summary == "55%")
        #expect(afterInvalidDetails.metrics.first { $0.name == "render" }?.value == "24%")
        #expect(afterInvalidDetails.metrics.first { $0.name == "tiler" }?.value == "12%")
        #expect(afterInvalidDetails.metrics.first { $0.name == "gpu-memory" }?.value == validMemory)
        #expect(afterInvalidDetails.metrics.first { $0.name == "allocated" }?.value == validAllocated)
        #expect(GPUSampler.percentText(140) == "100%")
        #expect(GPUSampler.percentText(-10) == "0%")
        #expect(GPUSampler.bytesText(Double.nan) == nil)
        #expect(GPUSampler.bytesText(Double(Int64.max)) == nil)
    }

    @Test func gpuRejectsNonFinitePrimaryUtilizationAndKeepsPreviousModule() {
        let context = MonitorSamplingContext(enabledMetricIDs: [], panelVisible: true)
        let previous = MonitorModule(
            kind: .gpu,
            value: 37,
            summary: "37%",
            metrics: [],
            samples: [37]
        )
        let sampler = GPUSampler(
            readGPU: {
                GPUReading(
                    utilization: .nan,
                    renderUtilization: 0,
                    tilerUtilization: 0,
                    usedMemory: 0,
                    allocatedMemory: 0
                )
            }
        )

        #expect(sampler.sample(previous: previous, context: context) == previous)
    }

    @Test func gpuSamplerIgnoresLegacyTemperatureMetric() {
        let sampler = GPUSampler(
            readGPU: {
                GPUReading(utilization: 15, renderUtilization: 10, tilerUtilization: nil,
                           usedMemory: 1_024, allocatedMemory: 2_048)
            }
        )
        let enabled = MonitorSamplingContext(enabledMetricIDs: ["temperature"], panelVisible: true)
        let original = sampler.sample(previous: nil, context: enabled)
        #expect(original.metrics.first { $0.name == "temperature" } == nil)
    }

    @Test func smcRetriesFailedConnectionButKeepsUnsupportedKeys() {
        var date = Date(timeIntervalSince1970: 1000)
        var attempts = 0
        let source = FakeTemperatureSource()
        let cache = SMCTemperatureCache(makeSource: {
            attempts += 1
            return attempts == 1 ? nil : source
        }, now: { date })
        #expect(cache.temperature() == nil)
        #expect(cache.temperature() == nil)
        #expect(attempts == 1)
        date.addTimeInterval(15)
        #expect(cache.temperature() == 55)
        source.value = nil
        #expect(cache.temperature() == nil)
        #expect(cache.temperature() == nil)
        #expect(attempts == 2)
        source.isConnectionValid = false
        #expect(cache.temperature() == nil)
        #expect(cache.temperature() == nil)
        #expect(attempts == 2)
        date.addTimeInterval(15)
        source.isConnectionValid = true
        source.value = 60
        #expect(cache.temperature() == 60)
        #expect(attempts == 3)
    }

    @Test func smcConnectionRetryRecoversAfterWallClockRollback() {
        var date = Date(timeIntervalSince1970: 10_000)
        var attempts = 0
        let source = FakeTemperatureSource()
        let cache = SMCTemperatureCache(makeSource: {
            attempts += 1
            return attempts == 1 ? nil : source
        }, now: { date })

        #expect(cache.temperature() == nil)
        date = date.addingTimeInterval(-3_600)
        #expect(cache.temperature() == 55)
        #expect(attempts == 2)
    }
}

nonisolated private final class FakeTemperatureSource: SMCTemperatureSource {
    var isConnectionValid = true
    var value: Double? = 55
    func cpuTemperature() -> Double? { value }
}
