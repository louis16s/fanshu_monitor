import Foundation

nonisolated enum MonitorSamplingPolicy {
    static func shouldCheckCodexAtStartup(visibleKinds: Set<MonitorKind>) -> Bool {
        visibleKinds.contains(.codex)
    }

    // GPU uses the same registry read and metric set in either context.
    // Let a warm-up already in progress complete instead of dropping its
    // result just when the panel wants to show its first sample.
    static func panelTransitionCarryover(visibleKinds: Set<MonitorKind>) -> Set<MonitorKind> {
        visibleKinds.intersection([.gpu])
    }

    static func activeKinds(
        visibleKinds: Set<MonitorKind>,
        panelVisible: Bool,
        ringSource: HaloRingSource,
        codexAlerts: Bool = false
    ) -> Set<MonitorKind> {
        guard !panelVisible else {
            return visibleKinds
        }

        let ringKinds: Set<MonitorKind>
        switch ringSource {
        case .combined:
            ringKinds = [.cpu, .gpu, .memory]
        case .cpu:
            ringKinds = [.cpu]
        case .gpu:
            ringKinds = [.gpu]
        case .memory:
            ringKinds = [.memory]
        case .battery:
            ringKinds = [.battery]
        case .codex, .codexWeekly:
            ringKinds = [.codex]
        }
        // GPU values come from one lightweight registry snapshot. Warm the
        // visible GPU module at its background cadence even for other rings.
        return visibleKinds.intersection(ringKinds.union(codexAlerts ? [.gpu, .codex] : [.gpu]))
    }
}

final class MonitorRefreshSchedule {
    static let foregroundCPUInterval: TimeInterval = 0.35

    let tickInterval: TimeInterval

    private var intervals: [MonitorKind: TimeInterval]
    private var lastRefreshDates: [MonitorKind: Date] = [:]

    init(
        tickInterval: TimeInterval = 0.8,
        intervals: [MonitorKind: TimeInterval] = [
            .cpu: 0.8, .gpu: 0.8, .memory: 0.8,
            .battery: 0.8, .codex: 5
        ]
    ) {
        self.tickInterval = tickInterval
        self.intervals = intervals
    }

    func dueKinds(
        at date: Date, visibleKinds: Set<MonitorKind>? = nil,
        panelVisible: Bool = true, isTimerTick: Bool = false
    ) -> [MonitorKind] {
        let kinds = visibleKinds ?? Set(MonitorKind.allCases)
        let dueKinds = MonitorKind.allCases.filter { kind in
            guard kinds.contains(kind) else { return false }
            let interval = effectiveInterval(for: kind, panelVisible: panelVisible)
            // The repeating timer already paces these modules. Rechecking elapsed
            // wall time would skip the tick after a slightly delayed delivery.
            if isTimerTick && panelVisible && interval <= tickInterval { return true }
            guard let lastRefreshDate = lastRefreshDates[kind] else {
                return true
            }

            // A wall-clock correction must not leave a module reserved until
            // the old timestamp is reached again.
            return date < lastRefreshDate || date.timeIntervalSince(lastRefreshDate) >= interval
        }
        markRefreshed(dueKinds, at: date)
        return dueKinds
    }

    func reset() {
        lastRefreshDates.removeAll()
    }

    func reset(_ kinds: some Sequence<MonitorKind>) {
        for kind in kinds {
            lastRefreshDates.removeValue(forKey: kind)
        }
    }

    func markRefreshed(_ kinds: some Sequence<MonitorKind>, at date: Date) {
        for kind in kinds {
            lastRefreshDates[kind] = date
        }
    }

    /// A request is reserved when it is scheduled so the timer cannot enqueue
    /// duplicate work. Failed or cancelled requests must release that
    /// reservation and become eligible on the next tick.
    func markFailed(_ kinds: some Sequence<MonitorKind>) {
        for kind in kinds {
            lastRefreshDates.removeValue(forKey: kind)
        }
    }

    func setInterval(_ interval: TimeInterval, for kind: MonitorKind) {
        intervals[kind] = max(tickInterval, interval)
    }

    func applyCodexRefresh(_ result: CodexRefreshResult) {
        setInterval(result.refreshInterval, for: .codex)
        // The launch time only reserves a slot. A slow response must not make
        // the next regular tick arrive before the cached quota expires.
        if result.scheduledRetryRefreshDate == nil, let date = result.lastSuccessfulRefreshDate {
            lastRefreshDates[.codex] = date
        }
    }

    static func dedicatedCPUInterval(panelVisible: Bool, visibleKinds: Set<MonitorKind>) -> TimeInterval? {
        panelVisible && visibleKinds.contains(.cpu) ? foregroundCPUInterval : nil
    }

    func timerInterval(panelVisible: Bool) -> TimeInterval {
        panelVisible ? tickInterval : max(tickInterval, 5)
    }

    private func effectiveInterval(for kind: MonitorKind, panelVisible: Bool) -> TimeInterval {
        let base = intervals[kind] ?? tickInterval
        guard !panelVisible else { return base }
        switch kind {
        case .cpu, .memory:
            return max(base, 5)
        case .gpu, .battery:
            return max(base, 15)
        case .codex:
            return max(base, 300)
        }
    }
}
