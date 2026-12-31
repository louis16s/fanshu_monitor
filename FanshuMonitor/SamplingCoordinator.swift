import Foundation

/// Owns module workers away from the main actor and lets independent modules
/// sample concurrently.
actor SamplingCoordinator {
    private var workers: [MonitorKind: MonitorModuleSamplerWorker] = [:]
    private let makeCodexSampler: @Sendable () -> CodexQuotaSampler
    private var codexSampler: CodexQuotaSampler?
    private var latestResidencyRequestID: UInt64 = 0

    init(makeCodexSampler: @escaping @Sendable () -> CodexQuotaSampler = { CodexQuotaSampler() }) {
        self.makeCodexSampler = makeCodexSampler
    }

    func retainSamplers(
        for visibleKinds: Set<MonitorKind>,
        requestID: UInt64
    ) async {
        guard !Task.isCancelled, requestID >= latestResidencyRequestID else { return }
        latestResidencyRequestID = requestID
        workers = workers.filter { visibleKinds.contains($0.key) }
        guard !visibleKinds.contains(.codex), let sampler = codexSampler else { return }

        // Detach before awaiting so a newer request can safely create a new sampler.
        codexSampler = nil
        await sampler.release()
    }

    #if DEBUG
    func loadedSamplerKinds() -> Set<MonitorKind> {
        var kinds = Set(workers.keys)
        if codexSampler != nil {
            kinds.insert(.codex)
        }
        return kinds
    }
    #endif

    func sampleModule(
        kind: MonitorKind,
        previous: MonitorModule?,
        enabledMetricIDs: Set<MetricID>,
        panelVisible: Bool
    ) async -> MonitorModule? {
        guard kind != .codex, !Task.isCancelled else { return nil }
        let worker = worker(for: kind)
        let context = MonitorSamplingContext(
            enabledMetricIDs: enabledMetricIDs,
            panelVisible: panelVisible
        )
        let module = await worker.sample(previous: previous, context: context)
        return Task.isCancelled ? nil : module
    }

    func refreshCodex(
        previous: MonitorModule?,
        force: Bool,
        refreshInterval: TimeInterval = 300,
        adaptiveRefreshInterval: TimeInterval = 60
    ) async -> CodexRefreshResult? {
        guard !Task.isCancelled else { return nil }
        let codexSampler = activeCodexSampler()
        let result = await codexSampler.refresh(
            previous: previous,
            force: force,
            refreshInterval: refreshInterval,
            adaptiveRefreshInterval: adaptiveRefreshInterval
        )
        // Hiding the module can unload the sampler while it reads.
        guard !Task.isCancelled, self.codexSampler === codexSampler else { return nil }
        return result
    }

    private func worker(for kind: MonitorKind) -> MonitorModuleSamplerWorker {
        if let worker = workers[kind] {
            return worker
        }
        let worker = MonitorModuleSamplerWorker(kind: kind)
        workers[kind] = worker
        return worker
    }

    private func activeCodexSampler() -> CodexQuotaSampler {
        if let codexSampler {
            return codexSampler
        }
        let sampler = makeCodexSampler()
        codexSampler = sampler
        return sampler
    }
}

nonisolated struct CodexRefreshResult: Sendable {
    let module: MonitorModule
    let lastSuccessfulRefreshDate: Date?
    let refreshInterval: TimeInterval
    let scheduledResetRefreshDate: Date?
    let scheduledRetryRefreshDate: Date?
}
