import AppKit
import Combine
import Darwin
import Foundation
import OSLog

@MainActor
final class MonitorStore: ObservableObject {
    let settings: MonitorSettings

    @Published private(set) var modules: [MonitorModule]
    @Published private(set) var codexTasks: [CodexTaskProgress] = []
    @Published private(set) var menuBarIconImage = MenuBarComputeRingIcon.image(
        load: 0,
        frame: 0,
        darkMode: false,
        loadLevel: .idle
    )
    @Published var isPanelVisible = false
    let panelExpansionState: PanelExpansionState
    let displayController = DisplayControlController()
    private var brightnessKeyEventTap: BrightnessKeyEventTap?
    let mouseController = MouseControlController()
    let lockScreenController = LockScreenPolicyController()
    lazy var updateChecker = UpdateChecker()
    private var allModules: [MonitorModule]
    private var menuBarFrame = 0
    private var displayedComputeLoad = 0.0
    private let refreshSchedule = MonitorRefreshSchedule()
    private var timerCancellable: AnyCancellable?
    private var foregroundCPUTimerCancellable: AnyCancellable?
    private var animationTimerCancellable: AnyCancellable?
    private let samplingCoordinator = SamplingCoordinator()
    private var samplingTasks: [MonitorKind: Task<Void, Never>] = [:]
    private var samplerResidencyTask: Task<Void, Never>?
    private var samplerResidencyRequestID: UInt64 = 0
    private var codexRefreshTask: Task<Void, Never>?
    private var codexResetRefreshTask: Task<Void, Never>?
    private var codexRetryRefreshTask: Task<Void, Never>?
    private var codexTaskProgressTask: Task<Void, Never>?
    private var codexTaskProgressTimerCancellable: AnyCancellable?
    private var codexTaskProgressGeneration = 0
    private let codexTaskProgressLoader: @Sendable () async -> [CodexTaskProgress]
    private var cancellables: Set<AnyCancellable> = []
    private var menuBarTargetComputeLoad = 0.0
    private var lastMenuBarIconKey = ""
    private var terminationSignalSource: DispatchSourceSignal?
    private var lastEnabledMetricsSnapshot: [MonitorKind: Set<MetricID>] = [:]

    init(
        settings: MonitorSettings? = nil,
        codexTaskProgressLoader: (@Sendable () async -> [CodexTaskProgress])? = nil
    ) {
        let taskProgressReader = CodexTaskProgressReader()
        self.codexTaskProgressLoader = codexTaskProgressLoader ?? {
            await taskProgressReader.load()
        }
        let settings = settings ?? MonitorSettings()
        let initialModules = MonitorKind.allCases.map { kind in
            if kind == .codex,
               settings.isVisible(.codex),
               let cachedModule = CodexQuotaCache.loadModule() {
                return cachedModule
            }
            return MonitorModule.placeholder(kind: kind)
        }
        self.settings = settings
        panelExpansionState = PanelExpansionState(defaults: settings.defaults)
        lastEnabledMetricsSnapshot = settings.enabledMetrics
        refreshSchedule.setInterval(settings.codexRefreshIntervalMinutes * 60, for: .codex)
        allModules = initialModules
        modules = initialModules.filter { settings.isVisible($0.kind) }
        guard !AppRuntime.isRunningTests else {
            return
        }
        if settings.updateChecksEnabled {
            Task { [updateChecker] in
                await updateChecker.checkAutomaticallyIfNeeded(enabled: true)
            }
        }
        let initialSamplingKinds = MonitorSamplingPolicy.activeKinds(
            visibleKinds: settings.visibleKinds,
            panelVisible: false,
            ringSource: settings.ringSource
        )
        samplerResidencyRequestID &+= 1
        let initialResidencyRequestID = samplerResidencyRequestID
        Task { [samplingCoordinator] in
            await samplingCoordinator.retainSamplers(
                for: initialSamplingKinds,
                requestID: initialResidencyRequestID
            )
        }
        advance(kinds: initialSamplingKinds.subtracting([.codex]))
        if MonitorSamplingPolicy.shouldCheckCodexAtStartup(visibleKinds: settings.visibleKinds) {
            refreshCodexUsage(force: true)
        }
        updateMenuBarTargetComputeLoadIfNeeded(force: true)
        updateMenuBarIcon(force: true)
        refreshSchedule.markRefreshed(settings.visibleKinds, at: Date())
        displayController.settings = settings
        brightnessKeyEventTap = BrightnessKeyEventTap(settings: settings, displayController: displayController)
        configureDisplayControlServices()
        mouseController.configure(settings: settings)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.configureDisplayControlServices()
                if !self.displayController.hasExternalScreen {
                    // Discover once after removal to release old DDC services, even with a closed panel.
                    self.displayController.refreshAsync()
                }
            }
            .store(in: &cancellables)
        lockScreenController.configure(settings: settings)
        configureTerminationSignalHandler()
        Publishers.MergeMany(
            settings.$displayModuleVisible.map { _ in () }.eraseToAnyPublisher(),
            settings.$displayBrightnessControlEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$displayVolumeControlEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$displayContrastControlEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$displayCapabilitiesEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$brightnessKeyInterceptionEnabled.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.configureDisplayControlServices()
        }
        .store(in: &cancellables)

        panelExpansionState.$collapsedStorageIDs
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.configureDisplayControlServices()
            }
            .store(in: &cancellables)

        settings.$displaySoftwareDimmingEnabled
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.displayController.settings = self.settings
            }
            .store(in: &cancellables)
        settings.$codexRefreshIntervalMinutes
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] minutes in
                guard let self else { return }
                self.refreshSchedule.setInterval(minutes * 60, for: .codex)
            }
            .store(in: &cancellables)
        settings.$updateChecksEnabled
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard enabled, let self else { return }
                Task { [updateChecker = self.updateChecker] in
                    await updateChecker.checkAutomaticallyIfNeeded(enabled: true)
                }
            }
            .store(in: &cancellables)
        settings.$enabledMetrics
            .map { enabledMetrics in
                let defaults = Set(
                    MonitorKind.codex.availableMetrics
                        .filter(\.isDefault)
                        .map(\.id)
                )
                return (enabledMetrics[.codex] ?? defaults).contains(.activeTasks)
            }
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.configureCodexTaskProgressMonitoring()
            }
            .store(in: &cancellables)
        settings.$ringSource
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.syncSamplerResidency()
                self.configureSamplingTimer()
                self.refreshMenuBarLoad()
            }
            .store(in: &cancellables)
        settings.$visibleKinds
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visibleKinds in
                guard let self else { return }
                if !visibleKinds.contains(.codex) {
                    self.codexRefreshTask?.cancel()
                    self.codexRefreshTask = nil
                    self.codexResetRefreshTask?.cancel()
                    self.codexResetRefreshTask = nil
                    self.codexRetryRefreshTask?.cancel()
                    self.codexRetryRefreshTask = nil
                }
                let activeKinds = self.activeSamplingKinds
                self.cancelSamplingTask()
                self.syncSamplerResidency()
                self.configureSamplingTimer()
                self.refreshSchedule.reset()
                self.modules = self.visibleModules(from: self.allModules)
                self.advance(kinds: activeKinds)
                self.configureCodexTaskProgressMonitoring()
                self.refreshMenuBarLoad()
            }
            .store(in: &cancellables)
        settings.$enabledMetrics
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newMetrics in
                guard let self else { return }
                let changedKinds = self.changedMetricKinds(from: newMetrics)
                guard !changedKinds.isEmpty else { return }
                for kind in changedKinds {
                    self.samplingTasks.removeValue(forKey: kind)?.cancel()
                }
                self.refreshSchedule.reset(changedKinds)
                self.advance(kinds: self.activeSamplingKinds.intersection(changedKinds))
            }
            .store(in: &cancellables)
        configureSamplingTimer()
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.refreshInputServicesAfterActivation()
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.prepareForTermination()
            }
            .store(in: &cancellables)
        animationTimerCancellable = Timer.publish(
            every: MonitorConstants.animationInterval,
            tolerance: MonitorConstants.animationInterval * 0.1,
            on: .main,
            in: .common
        )
            .autoconnect()
            .sink { [weak self] _ in
                self?.advanceAnimation()
            }
    }

    deinit {
        samplingTasks.values.forEach { $0.cancel() }
        samplingTasks.removeAll()
        samplerResidencyTask?.cancel()
        codexRefreshTask?.cancel()
        codexResetRefreshTask?.cancel()
        codexRetryRefreshTask?.cancel()
        codexTaskProgressTask?.cancel()
        codexTaskProgressTimerCancellable?.cancel()
        timerCancellable?.cancel()
        foregroundCPUTimerCancellable?.cancel()
        animationTimerCancellable?.cancel()
        terminationSignalSource?.cancel()
        cancellables.removeAll()
    }

    private func configureTerminationSignalHandler() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            self?.prepareForTermination()
            exit(EXIT_SUCCESS)
        }
        terminationSignalSource = source
        source.resume()
    }

    private func prepareForTermination() {
        lockScreenController.prepareForTermination()
        displayController.prepareForTermination()
    }

    var combinedComputeLoad: Double {
        switch settings.ringSource {
        case .combined:
            let cpuValue = visibleModuleValue(for: .cpu)
            let gpuValue = visibleModuleValue(for: .gpu)
            let memoryPressure = settings.isVisible(.memory)
                ? allModules.first { $0.kind == .memory }?.pressure ?? .unknown
                : .unknown
            return ComputeLoadModel.combined(
                cpuValue: cpuValue,
                gpuValue: gpuValue,
                memoryPressure: memoryPressure
            )
        case .cpu:
            return visibleModuleValue(for: .cpu)
        case .gpu:
            return visibleModuleValue(for: .gpu)
        case .memory:
            return visibleModuleValue(for: .memory)
        case .battery:
            return visibleModuleValue(for: .battery)
        case .codex:
            return visibleModuleValue(for: .codex)
        case .codexWeekly:
            return codexMetricPercent(.weekly)
        }
    }

    var haloRingLoadLevel: MenuBarComputeLoadLevel {
        switch settings.ringSource {
        case .combined, .cpu, .gpu, .battery:
            return ComputeLoadModel.loadLevel(for: combinedComputeLoad)
        case .codex, .codexWeekly:
            return ComputeLoadModel.quotaLevel(forRemaining: combinedComputeLoad)
        case .memory:
            guard settings.isVisible(.memory) else {
                return .idle
            }
            let pressure = allModules.first { $0.kind == .memory }?.pressure ?? .unknown
            switch pressure {
            case .normal: return .idle
            case .warning: return .busy
            case .critical: return .stressed
            case .unknown: return .working
            }
        }
    }

    private func codexMetricPercent(_ name: MetricID) -> Double {
        guard settings.isVisible(.codex) else {
            return 0
        }
        guard let value = allModules.first(where: { $0.kind == .codex })?
            .metrics
            .first(where: { $0.name == name })?
            .value
            .replacingOccurrences(of: "%", with: ""),
              let number = Double(value) else {
            return 0
        }
        return min(100, max(0, number))
    }

    private func visibleModuleValue(for kind: MonitorKind) -> Double {
        guard settings.isVisible(kind) else {
            return 0
        }
        return allModules.first { $0.kind == kind }?.value ?? 0
    }

    private func advance() {
        var eligible = activeSamplingKinds.subtracting(samplingTasks.keys)
        if foregroundCPUTimerCancellable != nil {
            eligible.remove(.cpu)
        }
        let kinds = refreshSchedule.dueKinds(
            at: Date(),
            visibleKinds: eligible,
            panelVisible: isPanelVisible,
            isTimerTick: true
        )
        guard !kinds.isEmpty else {
            return
        }
        advance(kinds: kinds)
    }

    private func advance(kinds: some Sequence<MonitorKind>) {
        var requestedKinds = Array(Set(kinds))
        if requestedKinds.contains(.codex) {
            requestedKinds.removeAll { $0 == .codex }
            refreshCodexUsage(force: false)
        }
        guard !requestedKinds.isEmpty else { return }

        let enabledMetrics = enabledSamplingMetrics(for: requestedKinds)
        let panelVisible = isPanelVisible
        let coordinator = samplingCoordinator
        let previousModules = allModules

        for kind in requestedKinds where samplingTasks[kind] == nil {
            refreshSchedule.markRefreshed([kind], at: Date())
            let previous = previousModules.first { $0.kind == kind }
            let metricIDs = enabledMetrics[kind] ?? []
            samplingTasks[kind] = Task { [weak self] in
                let module = await coordinator.sampleModule(
                    kind: kind,
                    previous: previous,
                    enabledMetricIDs: metricIDs,
                    panelVisible: panelVisible
                )
                guard let self else { return }

                // A retired request must not clear its replacement's slot.
                guard !Task.isCancelled else { return }
                self.samplingTasks[kind] = nil
                guard self.activeSamplingKinds.contains(kind) else { return }
                if let module {
                    self.mergeSampledModule(module)
                    if kind == .gpu, module.summary == "--" {
                        // Cold / temporarily absent driver data: retry on the
                        // next existing timer tick, without adding a timer.
                        self.refreshSchedule.markFailed([kind])
                    }
                } else {
                    self.refreshSchedule.markFailed([kind])
                }
            }
        }
    }

    private func mergeSampledModule(_ module: MonitorModule) {
        let mergedModules = MonitorModuleMergePolicy.replacing(module, in: allModules)
        guard mergedModules != allModules else { return }
        let previousLoad = combinedComputeLoad
        allModules = mergedModules
        modules = visibleModules(from: allModules)
        if abs(previousLoad - combinedComputeLoad) >= 0.01 {
            refreshMenuBarLoad(forceIcon: false)
        }
    }

    private func advanceAnimation() {
        menuBarFrame = (menuBarFrame + 1) % 48
        updateMenuBarTargetComputeLoadIfNeeded(force: true)
        let nextDisplayedComputeLoad = ComputeLoadModel.smoothedDisplayValue(
            current: displayedComputeLoad,
            target: menuBarTargetComputeLoad
        )
        if abs(nextDisplayedComputeLoad - displayedComputeLoad) >= 0.01 {
            displayedComputeLoad = nextDisplayedComputeLoad
        }
        updateMenuBarIcon()
    }

    private func refreshInputServicesAfterActivation() {
        brightnessKeyEventTap?.refreshPermissionState()
        mouseController.refreshButtonTapIfPossible()
    }

    private func configureDisplayControlServices() {
        displayController.settings = settings
        let hasExternalScreen = displayController.hasExternalScreen
        let demand = DisplayControlDemandPolicy.resolve(
            panelVisible: isPanelVisible,
            displaySectionExpanded: panelExpansionState.isExpanded(.display),
            displayModuleVisible: settings.displayModuleVisible,
            brightnessControlEnabled: settings.displayBrightnessControlEnabled,
            volumeControlEnabled: settings.displayVolumeControlEnabled,
            contrastControlEnabled: settings.displayContrastControlEnabled,
            capabilitiesEnabled: settings.displayCapabilitiesEnabled,
            brightnessKeyInterceptionEnabled: settings.brightnessKeyInterceptionEnabled,
            needsBuiltInBlackoutMaintenance: displayController.needsBuiltInBlackoutMaintenance,
            hasExternalDisplay: hasExternalScreen
        )
        let demandChanged = displayController.applyDemand(demand)

        if demand.controllerRequired {
            displayController.startAutomaticRefresh()
            if displayController.displays.isEmpty {
                displayController.refreshAsync()
            } else if demandChanged {
                displayController.refreshNow()
            }
        } else {
            displayController.stopAutomaticRefresh()
        }

        if settings.brightnessKeyInterceptionEnabled && hasExternalScreen {
            brightnessKeyEventTap?.start()
        } else {
            brightnessKeyEventTap?.stop()
        }
    }

    private func updateMenuBarTargetComputeLoadIfNeeded(force: Bool = false) {
        let currentLoad = combinedComputeLoad
        guard force || ComputeLoadModel.shouldUpdateMenuBarTarget(
            currentTarget: menuBarTargetComputeLoad,
            nextTarget: currentLoad
        ) else {
            return
        }

        menuBarTargetComputeLoad = currentLoad
    }

    private func refreshMenuBarLoad(forceIcon: Bool = true) {
        updateMenuBarTargetComputeLoadIfNeeded(force: true)
        displayedComputeLoad = menuBarTargetComputeLoad
        updateMenuBarIcon(force: forceIcon)
    }

    private func updateMenuBarIcon(force: Bool = false) {
        let darkMode = NSApp.effectiveAppearance.isDark
        let loadBucket = Int(displayedComputeLoad.rounded())
        let level = haloRingLoadLevel
        let key = "\(loadBucket)-\(menuBarFrame)-\(darkMode)-\(level)"
        guard force || key != lastMenuBarIconKey else {
            return
        }
        lastMenuBarIconKey = key
        menuBarIconImage = MenuBarComputeRingIcon.image(
            load: displayedComputeLoad,
            frame: menuBarFrame,
            darkMode: darkMode,
            loadLevel: level
        )
    }

    private func visibleModules(from modules: [MonitorModule]) -> [MonitorModule] {
        modules.filter { settings.isVisible($0.kind) }
    }

    func setPanelVisible(_ isVisible: Bool) {
        if isVisible {
            panelDidAppear()
        } else {
            panelDidDisappear()
        }
    }

    private func panelDidAppear() {
        guard !isPanelVisible else { return }
        isPanelVisible = true
        cancelSamplingTask(keeping: MonitorSamplingPolicy.panelTransitionCarryover(visibleKinds: settings.visibleKinds))
        configureDisplayControlServices()
        syncSamplerResidency()
        configureSamplingTimer()
        let visibleKinds = settings.visibleKinds
        refreshSchedule.markRefreshed(visibleKinds, at: Date())
        if visibleKinds.contains(.codex) {
            refreshCodexUsage(force: true)
        }
        let immediatelyVisibleKinds = visibleKinds.filter { $0 != .codex }
        advance(kinds: immediatelyVisibleKinds)
        configureCodexTaskProgressMonitoring()
    }

    private func panelDidDisappear() {
        guard isPanelVisible else { return }
        isPanelVisible = false
        cancelSamplingTask(keeping: MonitorSamplingPolicy.panelTransitionCarryover(visibleKinds: settings.visibleKinds))
        configureDisplayControlServices()
        syncSamplerResidency()
        configureSamplingTimer()
        configureCodexTaskProgressMonitoring()
    }

    private var activeSamplingKinds: Set<MonitorKind> {
        MonitorSamplingPolicy.activeKinds(
            visibleKinds: settings.visibleKinds,
            panelVisible: isPanelVisible,
            ringSource: settings.ringSource
        )
    }

    private func syncSamplerResidency() {
        let activeKinds = activeSamplingKinds
        if !activeKinds.contains(.codex) {
            codexResetRefreshTask?.cancel()
            codexResetRefreshTask = nil
            codexRetryRefreshTask?.cancel()
            codexRetryRefreshTask = nil
        }
        samplerResidencyRequestID &+= 1
        let requestID = samplerResidencyRequestID
        samplerResidencyTask?.cancel()
        samplerResidencyTask = Task { [samplingCoordinator] in
            await samplingCoordinator.retainSamplers(
                for: activeKinds,
                requestID: requestID
            )
        }
    }

    private func changedMetricKinds(
        from newMetrics: [MonitorKind: Set<MetricID>]
    ) -> Set<MonitorKind> {
        let allKinds = Set(lastEnabledMetricsSnapshot.keys).union(newMetrics.keys)
        let changedKinds = Set(allKinds.filter {
            lastEnabledMetricsSnapshot[$0] != newMetrics[$0]
        })
        lastEnabledMetricsSnapshot = newMetrics
        return changedKinds
    }

    private func cancelSamplingTask(keeping retainedKinds: Set<MonitorKind> = []) {
        let retiredKinds = Set(samplingTasks.keys).subtracting(retainedKinds)
        refreshSchedule.reset(retiredKinds)
        for kind in retiredKinds {
            // Cancellation is scoped to the retired task. A retained GPU task
            // can publish across the visibility transition; a cancelled task
            // cannot clear the slot of its replacement.
            samplingTasks.removeValue(forKey: kind)?.cancel()
        }
    }

    private func refreshCodexUsage(force: Bool) {
        guard settings.isVisible(.codex) else { return }
        refreshSchedule.markRefreshed([MonitorKind.codex], at: Date())
        let previous = allModules.first { $0.kind == .codex }
        let refreshInterval = settings.codexRefreshIntervalMinutes * 60
        let adaptiveRefreshInterval = settings.codexAdaptiveRefreshIntervalMinutes * 60
        let coordinator = samplingCoordinator
        codexRefreshTask?.cancel()
        codexRefreshTask = Task { [weak self] in
            guard let result = await coordinator.refreshCodex(
                previous: previous,
                force: force,
                refreshInterval: refreshInterval,
                adaptiveRefreshInterval: adaptiveRefreshInterval
            ),
                  let self,
                  !Task.isCancelled
            else {
                return
            }
            self.refreshSchedule.setInterval(result.refreshInterval, for: .codex)
            self.mergeSampledModule(result.module)
            self.scheduleCodexResetRefresh(at: result.scheduledResetRefreshDate)
            self.scheduleCodexRetryRefresh(at: result.scheduledRetryRefreshDate)
            self.refreshCodexTaskProgress()
            if !self.activeSamplingKinds.contains(.codex) {
                self.syncSamplerResidency()
            }
        }
    }

    private func scheduleCodexRetryRefresh(at date: Date?) {
        codexRetryRefreshTask?.cancel()
        codexRetryRefreshTask = nil
        guard activeSamplingKinds.contains(.codex), let date else { return }
        codexRetryRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            } catch {
                return
            }
            guard !Task.isCancelled, let self,
                  self.activeSamplingKinds.contains(.codex) else { return }
            self.refreshCodexUsage(force: false)
        }
    }

    private func scheduleCodexResetRefresh(at date: Date?) {
        codexResetRefreshTask?.cancel()
        codexResetRefreshTask = nil
        guard activeSamplingKinds.contains(.codex), let date else { return }

        codexResetRefreshTask = Task { [weak self] in
            let delay = max(0, date.timeIntervalSinceNow)
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            // The sampler owns the deadline: a regular sample may already have consumed it.
            guard !Task.isCancelled, let self,
                  self.activeSamplingKinds.contains(.codex) else { return }
            self.refreshCodexUsage(force: false)
        }
    }

    func configureCodexTaskProgressMonitoring() {
        let shouldMonitor = isPanelVisible
            && settings.isVisible(.codex)
            && settings.isMetricEnabled(.activeTasks, for: .codex)
        guard shouldMonitor != (codexTaskProgressTimerCancellable != nil) else { return }

        codexTaskProgressGeneration &+= 1
        codexTaskProgressTimerCancellable?.cancel()
        codexTaskProgressTimerCancellable = nil
        codexTaskProgressTask?.cancel()
        codexTaskProgressTask = nil

        guard shouldMonitor else {
            clearCodexTaskProgress()
            return
        }
        refreshCodexTaskProgress()
        codexTaskProgressTimerCancellable = Timer.publish(
            every: 2,
            tolerance: 0.4,
            on: .main,
            in: .common
        )
        .autoconnect()
        .sink { [weak self] _ in
            self?.refreshCodexTaskProgress()
        }
    }

    func refreshCodexTaskProgress() {
        guard isPanelVisible,
              settings.isVisible(.codex),
              settings.isMetricEnabled(.activeTasks, for: .codex),
              codexTaskProgressTask == nil else {
            return
        }
        let generation = codexTaskProgressGeneration
        codexTaskProgressTask = Task { [weak self] in
            guard let loader = self?.codexTaskProgressLoader else { return }
            let tasks = await loader()
            guard let self else { return }
            guard generation == self.codexTaskProgressGeneration else { return }
            self.codexTaskProgressTask = nil
            guard !Task.isCancelled else { return }
            self.applyCodexTaskProgress(tasks)
        }
    }

    private func applyCodexTaskProgress(_ tasks: [CodexTaskProgress]) {
        guard settings.isMetricEnabled(.activeTasks, for: .codex) else {
            clearCodexTaskProgress()
            return
        }
        guard codexTasks != tasks else { return }
        codexTasks = tasks
    }

    private func clearCodexTaskProgress() {
        guard !codexTasks.isEmpty else { return }
        codexTasks = []
    }

    private func enabledSamplingMetrics(
        for kinds: some Sequence<MonitorKind>
    ) -> [MonitorKind: Set<MetricID>] {
        Dictionary(uniqueKeysWithValues: kinds.map { kind in
            let metricIDs = settings.enabledMetrics[kind]
                ?? Set(kind.availableMetrics.filter(\.isDefault).map(\.id))
            return (kind, metricIDs)
        })
    }

    private func configureSamplingTimer() {
        timerCancellable?.cancel()
        timerCancellable = nil
        foregroundCPUTimerCancellable?.cancel()
        foregroundCPUTimerCancellable = nil
        guard !activeSamplingKinds.isEmpty else {
            return
        }
        if let interval = MonitorRefreshSchedule.dedicatedCPUInterval(
            panelVisible: isPanelVisible, visibleKinds: settings.visibleKinds
        ) {
            foregroundCPUTimerCancellable = Timer.publish(
                every: interval, tolerance: 0.035, on: .main, in: .common
            )
            .autoconnect()
            .sink { [weak self] _ in
                guard let self, self.isPanelVisible, self.settings.isVisible(.cpu) else { return }
                self.advance(kinds: [MonitorKind.cpu])
            }
        }
        let interval = refreshSchedule.timerInterval(panelVisible: isPanelVisible)
        timerCancellable = Timer.publish(
            every: interval,
            tolerance: max(0.1, interval * 0.1),
            on: .main,
            in: .common
        )
        .autoconnect()
        .sink { [weak self] _ in
            self?.advance()
        }
    }

}
