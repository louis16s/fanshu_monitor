import AppKit
import Combine
import CoreGraphics
import Foundation
import OSLog

nonisolated struct DisplayControlDemand: Equatable {
    let controllerRequired: Bool
    let activeControls: Set<DisplayControlKind>
    let capabilitiesRequested: Bool
    let panelControlsActive: Bool
    let nativeBrightnessSyncActive: Bool

    static let inactive = DisplayControlDemand(
        controllerRequired: false,
        activeControls: [],
        capabilitiesRequested: false,
        panelControlsActive: false,
        nativeBrightnessSyncActive: false
    )
}

nonisolated enum DisplayControlDemandPolicy {
    static func resolve(
        panelVisible: Bool,
        displaySectionExpanded: Bool,
        displayModuleVisible: Bool,
        brightnessControlEnabled: Bool,
        volumeControlEnabled: Bool,
        contrastControlEnabled: Bool,
        capabilitiesEnabled: Bool,
        brightnessKeyInterceptionEnabled: Bool,
        needsBuiltInBlackoutMaintenance: Bool,
        hasExternalDisplay: Bool = true
    ) -> DisplayControlDemand {
        let panelControlsActive = panelVisible && displayModuleVisible && displaySectionExpanded
        let nativeBrightnessSyncActive = panelVisible
            && displayModuleVisible
            && brightnessControlEnabled
            && !hasExternalDisplay
        var activeControls: Set<DisplayControlKind> = []
        if (hasExternalDisplay && brightnessKeyInterceptionEnabled)
            || (panelControlsActive && brightnessControlEnabled)
            || nativeBrightnessSyncActive {
            activeControls.insert(.brightness)
        }
        if hasExternalDisplay && panelControlsActive && volumeControlEnabled {
            activeControls.insert(.volume)
        }
        if hasExternalDisplay && panelControlsActive && contrastControlEnabled {
            activeControls.insert(.contrast)
        }

        return DisplayControlDemand(
            controllerRequired: (hasExternalDisplay && brightnessKeyInterceptionEnabled)
                || needsBuiltInBlackoutMaintenance
                || (panelVisible && displayModuleVisible),
            activeControls: activeControls,
            capabilitiesRequested: hasExternalDisplay && panelControlsActive && capabilitiesEnabled,
            panelControlsActive: panelControlsActive,
            nativeBrightnessSyncActive: nativeBrightnessSyncActive
        )
    }
}

@MainActor
final class DisplayControlController: ObservableObject {
    var hasExternalScreen: Bool {
        NSScreen.screens.contains { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) == 0
        }
    }
    @Published private(set) var displays: [ControlledDisplay] = []
    @Published private var builtInBlackoutDisplayIDs: Set<CGDirectDisplayID> = []
    @Published private(set) var builtInBlackoutActionFailed = false
    @Published private(set) var builtInBlackoutOperationPending = false
    @Published private var pendingValues: [CGDirectDisplayID: [DisplayControlKind: Double]] = [:]
    @Published private(set) var displayModeApplyingIDs: Set<CGDirectDisplayID> = []
    @Published private(set) var displayModeFailureIDs: Set<CGDirectDisplayID> = []

    private static let builtInBlackoutPreferenceKey = "displayControl.builtInBlackoutDesired"
    private let service = DisplayControlService()
    private let worker = DisplayControlWorker()
    private let defaults = UserDefaults.standard
    private var fallbackValues: [CGDirectDisplayID: [DisplayControlKind: Double]] = [:]
    private var recentWrittenValues: [ControlKey: RecentDisplayValue] = [:]
    private var latestWriteSequences: [ControlKey: UInt64] = [:]
    private var latestConfirmedWriteSequences: [ControlKey: UInt64] = [:]
    private var nextWriteSequence: UInt64 = 0
    private var writeLifecycleGeneration: UInt64 = 0
    private var nextUnavailableBrightnessProbeDate = Date.distantPast
    private var screenChangeObserver: NSObjectProtocol?
    private var didWakeObserver: NSObjectProtocol?
    private var screensDidWakeObserver: NSObjectProtocol?
    private var powerEventBridge: DisplayPowerEventBridge?
    private var hardwareTopologyMonitor: DisplayHardwareTopologyMonitor?
    private var refreshWorkItem: DispatchWorkItem?
    private var discoveryRefreshInFlight = false
    private var discoveryRefreshPending = false
    private var nextMissingBrightnessProbeDate = Date.distantPast
    private var wakeRefreshGeneration = 0
    private var displayCallbackRegistered = false
    private var nativeBrightnessSyncTask: Task<Void, Never>?
    private var nativeBrightnessSyncGeneration = 0
    private var nativeBrightnessReadsInFlight: Set<CGDirectDisplayID> = []
    private var cachedBuiltInDisplay: ControlledDisplay?
    private var builtInDisconnectRecoveryPending = false
    private var recoveryGeneration: UInt64 = 0
    private var builtInBlackoutSuspendedForMissingExternal = false
    private var builtInDisconnectWatchdogTask: Task<Void, Never>?
    private var builtInDisconnectWatchdogGeneration = 0
    private var isSystemSleeping = false
    private var controlDemand = DisplayControlDemand.inactive
    private lazy var blackoutIntentState = DisplayBlackoutIntentState(
        desired: defaults.bool(forKey: Self.builtInBlackoutPreferenceKey)
    )
    private lazy var topologyMaintenanceCoordinator = DisplayTopologyMaintenanceCoordinator(
        worker: worker,
        service: service,
        blackoutDesired: { [blackoutIntentState] in
            blackoutIntentState.isDesired
        },
        topologyApplied: { [weak self] displayIDs in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.builtInBlackoutDisplayIDs.formUnion(displayIDs)
                self.builtInBlackoutActionFailed = false
                self.builtInBlackoutSuspendedForMissingExternal = false
                self.scheduleRefresh(delay: 0.03)
            }
        }
    )
    private var isBuiltInBlackoutDesired: Bool {
        get {
            defaults.bool(forKey: Self.builtInBlackoutPreferenceKey)
        }
        set {
            defaults.set(newValue, forKey: Self.builtInBlackoutPreferenceKey)
            blackoutIntentState.setDesired(newValue)
            if !newValue {
                topologyMaintenanceCoordinator.cancel()
            }
            configureBuiltInDisconnectWatchdog()
        }
    }
    var needsBuiltInBlackoutMaintenance: Bool {
        isBuiltInBlackoutDesired
            || !builtInBlackoutDisplayIDs.isEmpty
            || service.hasOfflineCachedBuiltInDisplay()
    }
    weak var settings: MonitorSettings? {
        didSet {
            let enabled = settings?.displaySoftwareDimmingEnabled ?? true
            guard service.softwareDimmingEnabled != enabled else { return }
            service.softwareDimmingEnabled = enabled
            if service.softwareDimmingEnabled {
                syncSoftwareDimming()
            } else {
                service.clearSoftwareDimming()
            }
        }
    }

    deinit {
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
        }
        if let didWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(didWakeObserver)
        }
        if let screensDidWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(screensDidWakeObserver)
        }
        if displayCallbackRegistered {
            CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        }
        nativeBrightnessSyncTask?.cancel()
        builtInDisconnectWatchdogTask?.cancel()
        powerEventBridge?.stop()
        Task { @MainActor [service] in
            service.clearBuiltInBlackouts()
            service.clearSoftwareDimming()
        }
    }

    func refreshAsync() {
        guard !isSystemSleeping else { return }
        guard !discoveryRefreshInFlight else {
            discoveryRefreshPending = true
            return
        }
        discoveryRefreshInFlight = true
        discoveryRefreshPending = false
        let generation = wakeRefreshGeneration
        let controls = activeControls
        worker.refresh(service: service, activeControls: controls) { [weak self] detectedDisplays in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                defer {
                    self.discoveryRefreshInFlight = false
                    if self.discoveryRefreshPending,
                       self.controlDemand.controllerRequired,
                       !self.isSystemSleeping {
                        self.refreshAsync()
                    }
                }
                guard !self.isSystemSleeping, generation == self.wakeRefreshGeneration else { return }
                AppLogger.ui.info("Display refresh completed, found \(detectedDisplays.count) displays")
                if let builtInDisplay = detectedDisplays.first(where: \.isBuiltIn) {
                    self.cachedBuiltInDisplay = builtInDisplay
                }
                let restoredBuiltInDisplayIDs = self.service.reconcileRestoredBuiltInDisplays(
                    candidates: self.builtInBlackoutDisplayIDs
                )
                if !restoredBuiltInDisplayIDs.isEmpty {
                    self.builtInBlackoutDisplayIDs.subtract(restoredBuiltInDisplayIDs)
                    AppLogger.ui.notice(
                        "Reconciled externally restored built-in displays: \(restoredBuiltInDisplayIDs.map { String($0) }.joined(separator: ","), privacy: .public)"
                    )
                }
                var mergedDisplays = detectedDisplays.map { detectedDisplay in
                    var display = self.mergedDisplayValues(for: detectedDisplay)
                    if self.controlDemand.capabilitiesRequested {
                        display.capabilities = DisplayCapabilityProbe.snapshot(
                            displayID: display.id,
                            kind: display.kind
                        )
                    }
                    return display
                }
                let cachedBuiltInRow = self.cachedBuiltInDisplay
                    ?? self.service.isolatedBuiltInPlaceholder()
                if BuiltInDisplayPresentationPolicy.shouldKeepCachedRow(
                    detectedBuiltInCount: mergedDisplays.filter(\.isBuiltIn).count,
                    blackoutDesired: self.isBuiltInBlackoutDesired,
                    isolatedDisplayCount: self.builtInBlackoutDisplayIDs.count,
                    hasCachedDisplay: cachedBuiltInRow != nil
                ),
                   !mergedDisplays.contains(where: \.isBuiltIn),
                   var cachedBuiltInDisplay = cachedBuiltInRow {
                    cachedBuiltInDisplay.brightness = 0
                    cachedBuiltInDisplay.supportsBrightness = false
                    cachedBuiltInDisplay.brightnessUnavailableReason = "已关闭"
                    mergedDisplays.insert(cachedBuiltInDisplay, at: 0)
                    self.cachedBuiltInDisplay = cachedBuiltInDisplay
                    self.builtInBlackoutDisplayIDs.insert(cachedBuiltInDisplay.id)
                    AppLogger.ui.info(
                        "Merged isolated built-in display row with ID \(cachedBuiltInDisplay.id)"
                    )
                }
                if self.displays != mergedDisplays {
                    let removed = Set(self.displays.map(\.id)).subtracting(mergedDisplays.map(\.id))
                    if !removed.isEmpty { self.retireDisplayState(removed) }
                    self.displays = mergedDisplays
                }
                for display in mergedDisplays {
                    self.seedFallbackValues(for: display)
                }
                self.syncBuiltInBlackouts()
                if !detectedDisplays.isEmpty {
                    self.service.resumeSoftwareDimmingAfterDisplaySleep()
                    self.syncSoftwareDimming()
                }
                self.configureNativeBrightnessSync()
            }
        }
    }

    func refreshNow() {
        refreshWorkItem?.cancel()
        invalidateDisplayDiscovery(resetDDC: true)
        refreshAsync()
    }

    func isBuiltInBlackoutEnabled(displayID: CGDirectDisplayID) -> Bool {
        builtInBlackoutDisplayIDs.contains(displayID)
    }

    func applyDisplayMode(_ mode: DisplayModeOption, displayID: CGDirectDisplayID) {
        guard !isSystemSleeping,
              let display = displays.first(where: { $0.id == displayID }),
              !display.isBuiltIn,
              display.availableDisplayModes.contains(mode),
              !displayModeApplyingIDs.contains(displayID)
        else { return }

        displayModeFailureIDs.remove(displayID)
        displayModeApplyingIDs.insert(displayID)
        worker.applyDisplayMode(mode, displayID: displayID, service: service) { [weak self] succeeded in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.displayModeApplyingIDs.remove(displayID)
                if succeeded {
                    self.displayModeFailureIDs.remove(displayID)
                    self.scheduleRefresh(delay: 0.35)
                } else {
                    self.displayModeFailureIDs.insert(displayID)
                    AppLogger.ui.error("Failed to apply display mode for display \(displayID)")
                }
            }
        }
    }

    func toggleBuiltInBlackout(displayID: CGDirectDisplayID) {
        guard !isSystemSleeping else { return }
        guard let display = displays.first(where: { $0.id == displayID }),
              display.isBuiltIn
        else {
            AppLogger.ui.error("Ignored built-in display toggle because display ID \(displayID) is unavailable")
            return
        }

        let shouldEnable = !builtInBlackoutDisplayIDs.contains(displayID)
        guard !builtInBlackoutOperationPending else {
            AppLogger.ui.debug("Ignored duplicate built-in display topology request")
            return
        }
        cancelBuiltInRecovery()
        builtInBlackoutActionFailed = false
        builtInBlackoutOperationPending = true
        AppLogger.ui.notice(
            "Requesting built-in display blackout: \(shouldEnable, privacy: .public), display ID: \(displayID)"
        )
        worker.setBuiltInBlackout(
            shouldEnable,
            display: display,
            displays: displays,
            service: service
        ) { [self] succeeded in
            Task { @MainActor [self] in
                self.builtInBlackoutOperationPending = false
                self.builtInBlackoutActionFailed = !succeeded
                guard succeeded else {
                    AppLogger.ui.error(
                        "Built-in display topology request failed, blackout: \(shouldEnable, privacy: .public), display ID: \(displayID)"
                    )
                    self.scheduleRefresh(delay: 0.2)
                    return
                }
                if shouldEnable {
                    self.cachedBuiltInDisplay = display
                    self.builtInBlackoutSuspendedForMissingExternal = false
                    self.isBuiltInBlackoutDesired = true
                    self.builtInBlackoutDisplayIDs.insert(displayID)
                } else {
                    self.builtInBlackoutSuspendedForMissingExternal = false
                    self.isBuiltInBlackoutDesired = false
                    self.builtInBlackoutDisplayIDs.remove(displayID)
                }
                AppLogger.ui.notice(
                    "Built-in display topology request completed, blackout: \(shouldEnable, privacy: .public), display ID: \(displayID)"
                )
                self.scheduleRefresh(delay: 0.2)
            }
        }
    }

    func startAutomaticRefresh() {
        let needsExternalMonitoring = hasExternalScreen || needsBuiltInBlackoutMaintenance
        if !needsExternalMonitoring {
            powerEventBridge?.stop()
            powerEventBridge = nil
            hardwareTopologyMonitor?.stop()
            hardwareTopologyMonitor = nil
            topologyMaintenanceCoordinator.cancel()
        }
        if screenChangeObserver == nil {
            screenChangeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let controller = self else { return }
                Task { @MainActor in
                    controller.handleDisplayTopologySignal()
                }
            }
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if didWakeObserver == nil {
            didWakeObserver = workspaceCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let controller = self else { return }
                Task { @MainActor in
                    controller.scheduleWakeDiscoveryRefreshes()
                }
            }
        }
        if screensDidWakeObserver == nil {
            screensDidWakeObserver = workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let controller = self else { return }
                Task { @MainActor in
                    controller.scheduleWakeDiscoveryRefreshes()
                }
            }
        }

        if needsExternalMonitoring && powerEventBridge == nil {
            let topologyMaintenanceCoordinator = topologyMaintenanceCoordinator
            let service = service
            let worker = worker
            let bridge = DisplayPowerEventBridge(
                earlyHandler: { event in
                    if case .willSleep = event {
                        service.suspendSoftwareDimmingForDisplaySleep()
                        worker.cancelPendingWrites()
                        worker.cancelBuiltInRecovery()
                    }
                    topologyMaintenanceCoordinator.handle(event)
                },
                handler: { [weak self] event in
                    self?.handlePowerEvent(event)
                }
            )
            powerEventBridge = bridge
            bridge.start()
        }

        if needsExternalMonitoring && hardwareTopologyMonitor == nil {
            let monitor = DisplayHardwareTopologyMonitor(
                topologyChanged: { [weak self] event in
                    self?.handleHardwareTopologyEvent(event)
                },
                lastExternalServiceRemoved: { [weak self] in
                    self?.handleConfirmedExternalHardwareDisconnect()
                }
            )
            if monitor.start() {
                hardwareTopologyMonitor = monitor
                Task { @MainActor [weak self, monitor] in
                    guard let self,
                          self.hardwareTopologyMonitor === monitor,
                          let externalServiceCount = await monitor.externalServiceCount()
                    else { return }
                    AppLogger.ui.notice(
                        "Display hardware monitor started with \(externalServiceCount, privacy: .public) external services"
                    )
                }
            }
        }

        if !displayCallbackRegistered {
            let pointer = Unmanaged.passUnretained(self).toOpaque()
            let result = CGDisplayRegisterReconfigurationCallback(
                displayReconfigurationCallback,
                pointer
            )
            if result == .success {
                displayCallbackRegistered = true
            } else {
                AppLogger.ui.error(
                    "Unable to register display reconfiguration callback: \(result.rawValue, privacy: .public)"
                )
            }
        }
        configureBuiltInDisconnectWatchdog()
        configureNativeBrightnessSync()
    }

    func stopAutomaticRefresh() {
        refreshWorkItem?.cancel()
        refreshWorkItem = nil
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
            self.screenChangeObserver = nil
        }
        if let didWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(didWakeObserver)
            self.didWakeObserver = nil
        }
        if let screensDidWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(screensDidWakeObserver)
            self.screensDidWakeObserver = nil
        }
        if displayCallbackRegistered {
            CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
            displayCallbackRegistered = false
        }
        // Dimming outlives panel demand; keep its sleep/wake lifecycle active.
        if !service.hasSoftwareDimmingRequests {
            powerEventBridge?.stop()
            powerEventBridge = nil
        }
        topologyMaintenanceCoordinator.cancel()
        hardwareTopologyMonitor?.stop()
        hardwareTopologyMonitor = nil
        builtInDisconnectWatchdogTask?.cancel()
        builtInDisconnectWatchdogTask = nil
        stopNativeBrightnessSync()
    }

    func prepareForTermination() {
        isSystemSleeping = true
        writeLifecycleGeneration &+= 1
        cancelBuiltInRecovery()
        worker.cancelPendingWrites()
        wakeRefreshGeneration &+= 1
        refreshWorkItem?.cancel()
        builtInDisconnectWatchdogTask?.cancel()
        topologyMaintenanceCoordinator.cancel()
        service.clearSoftwareDimming()
        // Restore the physical topology without clearing the user's next-launch preference.
        service.clearBuiltInBlackouts()
        builtInBlackoutDisplayIDs.removeAll()
        builtInBlackoutOperationPending = false
        builtInBlackoutActionFailed = false
    }

    @discardableResult
    func applyDemand(_ demand: DisplayControlDemand) -> Bool {
        guard controlDemand != demand else { return false }
        controlDemand = demand
        configureNativeBrightnessSync()
        return true
    }

    func scheduleRefresh(delay: TimeInterval = 0.45) {
        refreshWorkItem?.cancel()
        invalidateDisplayDiscovery()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.refreshAsync()
            }
        }
        refreshWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func handleDisplayReconfiguration(
        displayID: CGDirectDisplayID,
        flags: CGDisplayChangeSummaryFlags
    ) {
        AppLogger.ui.debug(
            "Display reconfiguration for ID \(displayID), flags: \(flags.rawValue, privacy: .public)"
        )
        let isRemoval = flags.contains(.removeFlag) || flags.contains(.disabledFlag)
        scheduleRefresh(delay: isRemoval ? 0.12 : 0.45)
        if isRemoval, displayID == cachedBuiltInDisplay?.id {
            return
        }
        // CoreGraphics reports a removal while an external monitor is
        // restarting. The hardware topology monitor performs the confirmed
        // disconnect check; do not let this transient callback force the
        // built-in panel back on during a monitor power-cycle.
        if isRemoval, hardwareTopologyMonitor != nil {
            return
        }
        guard needsBuiltInDisconnectRecovery else { return }
        recoverBuiltInDisplayAfterExternalDisconnect(
            triggerDisplayID: displayID,
            forceRestore: false
        )
    }

    private func handleDisplayTopologySignal() {
        scheduleRefresh(delay: 0.12)
        guard needsBuiltInDisconnectRecovery else { return }
        recoverBuiltInDisplayAfterExternalDisconnect(triggerDisplayID: 0)
    }

    private func handleConfirmedExternalHardwareDisconnect() {
        guard DisplayWakeMaintenancePolicy.shouldVerifyExternalDisconnect(
            isSystemSleeping: isSystemSleeping
        ) else {
            return
        }
        guard !service.hasUsableExternalDisplay() else {
            AppLogger.ui.debug(
                "Skipped external disconnect recovery because an active external display remains"
            )
            return
        }
        scheduleRefresh(delay: 0.15)
        guard requiresPhysicalBuiltInRestore else { return }
        recoverBuiltInDisplayAfterExternalDisconnect(
            triggerDisplayID: 0,
            forceRestore: true
        )
    }

    private func handleHardwareTopologyEvent(_ event: DisplayHardwareTopologyEvent) {
        switch event {
        case .externalServiceAdded:
            cancelBuiltInRecovery()
            invalidateDisplayDiscovery(resetDDC: true)
            scheduleRefresh(delay: DisplayExternalConnectionPolicy.discoveryDelay)
            scheduleExternalConnectionMaintenance()
        case .externalServiceRemoved, .displayServiceChanged:
            invalidateDisplayDiscovery(resetDDC: true)
            scheduleRefresh(delay: 0.15)
        }
    }

    private func scheduleExternalConnectionMaintenance() {
        guard !isSystemSleeping else { return }
        guard isBuiltInBlackoutDesired else { return }
        invalidateDisplayDiscovery()
        builtInBlackoutSuspendedForMissingExternal = false
        topologyMaintenanceCoordinator.requestExternalConnectionMaintenance()
    }

    func scheduleWakeDiscoveryRefreshes(early: Bool = false) {
        AppLogger.ui.notice("Display wake detected; refreshing display inventory")
        invalidateDisplayDiscovery(resetDDC: true)
        if isBuiltInBlackoutDesired {
            // NSWorkspace wake notifications are a fallback for power events
            // that WindowServer can omit after repeated dark-wake cycles.
            topologyMaintenanceCoordinator.requestExternalConnectionMaintenance()
        }
        wakeRefreshGeneration &+= 1
        let generation = wakeRefreshGeneration
        let delays: [TimeInterval] = early
            ? [0.08, 0.35, 0.9]
            : [0.12, 0.6, 1.6]

        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                Task { @MainActor in
                    guard let self, generation == self.wakeRefreshGeneration else { return }
                    self.invalidateDisplayDiscovery(resetDDC: true)
                    self.refreshAsync()
                }
            }
        }
    }

    private func handlePowerEvent(_ event: DisplayPowerEvent) {
        switch event {
        case .willSleep:
            isSystemSleeping = true
            writeLifecycleGeneration &+= 1
            wakeRefreshGeneration &+= 1
            refreshWorkItem?.cancel()
            cancelBuiltInRecovery()
            worker.cancelPendingWrites()
            latestWriteSequences.removeAll()
            pendingValues.removeAll()
            stopNativeBrightnessSync()
            hardwareTopologyMonitor?.setSystemSleeping(true)
            service.suspendSoftwareDimmingForDisplaySleep()
            guard isBuiltInBlackoutDesired else { return }
            AppLogger.ui.notice("Preparing isolated built-in display for sleep")
        case .willPowerOn:
            isSystemSleeping = false
            hardwareTopologyMonitor?.setSystemSleeping(false)
            scheduleWakeDiscoveryRefreshes(early: true)
        case .hasPoweredOn:
            isSystemSleeping = false
            hardwareTopologyMonitor?.setSystemSleeping(false)
            scheduleWakeDiscoveryRefreshes()
        }
    }

    func brightnessDisplayUnderMouse() -> ControlledDisplay? {
        if let primaryDisplayID = primaryDisplayIDUnderMouse() {
            if displays.isEmpty {
                AppLogger.ui.debug("Brightness key target list is empty; scheduling display refresh")
                refreshMissingBrightnessTargetIfNeeded()
                return nil
            }

            guard let primaryDisplay = displays.first(where: { $0.id == primaryDisplayID }) else {
                AppLogger.ui.debug("Brightness key primary display \(primaryDisplayID) is not in controller list; scheduling display refresh")
                refreshMissingBrightnessTargetIfNeeded()
                return nil
            }

            if primaryDisplay.isBuiltIn {
                AppLogger.ui.debug("Brightness key pass-through: mouse is on built-in display \(primaryDisplayID)")
                return nil
            }

            if primaryDisplay.supports(.brightness) {
                return primaryDisplay
            }

            AppLogger.ui.debug(
                "Brightness key pass-through: primary external display \(primaryDisplayID) does not support brightness, reason: \(primaryDisplay.brightnessUnavailableReason ?? "unknown", privacy: .public)"
            )
            retryUnavailableBrightnessDiscovery(for: primaryDisplay)
            return nil
        }

        let candidateIDs = displayIDsUnderMouse()
        guard !candidateIDs.isEmpty else {
            AppLogger.ui.debug("Brightness key pass-through: no display under mouse")
            return nil
        }
        if displays.isEmpty {
            AppLogger.ui.debug("Brightness key target list is empty; scheduling display refresh")
            refreshMissingBrightnessTargetIfNeeded()
            return nil
        }

        if let target = brightnessTarget(from: candidateIDs) {
            return target
        }

        AppLogger.ui.debug("Brightness key target not ready; scheduling display refresh")
        refreshMissingBrightnessTargetIfNeeded()

        if candidateIDs.contains(where: { candidateID in
            displays.first(where: { $0.id == candidateID })?.isBuiltIn == true
        }) {
            AppLogger.ui.debug("Brightness key pass-through: mouse is on built-in display")
            return nil
        }

        AppLogger.ui.debug("Brightness key pass-through: no controllable external display under mouse")
        return nil
    }

    private func brightnessTarget(from candidateIDs: [CGDirectDisplayID]) -> ControlledDisplay? {
        for displayID in candidateIDs {
            guard let display = displays.first(where: { $0.id == displayID }) else {
                AppLogger.ui.debug("Brightness key candidate \(displayID) is not in controller list")
                continue
            }
            if display.isBuiltIn {
                continue
            }
            if display.supports(.brightness) {
                return display
            }
            AppLogger.ui.debug(
                "Brightness key candidate \(displayID) does not support brightness, reason: \(display.brightnessUnavailableReason ?? "unknown", privacy: .public)"
            )
        }
        return nil
    }

    private func retryUnavailableBrightnessDiscovery(for display: ControlledDisplay) {
        guard !isSystemSleeping, display.kind == .externalDDC,
              activeControls.contains(.brightness), Date() >= nextUnavailableBrightnessProbeDate else { return }
        nextUnavailableBrightnessProbeDate = Date().addingTimeInterval(30)
        refreshNow()
    }

    private func refreshMissingBrightnessTargetIfNeeded() {
        let now = Date()
        guard !isSystemSleeping, now >= nextMissingBrightnessProbeDate else { return }
        nextMissingBrightnessProbeDate = now.addingTimeInterval(2)
        refreshNow()
    }

    private func primaryDisplayIDUnderMouse() -> CGDirectDisplayID? {
        let mouseLocation = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) else {
            return nil
        }
        return screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private func displayIDsUnderMouse() -> [CGDirectDisplayID] {
        let mouseLocation = NSEvent.mouseLocation
        var candidates: [CGDirectDisplayID] = []

        func append(_ displayID: CGDirectDisplayID?) {
            guard let displayID, displayID != 0, !candidates.contains(displayID) else { return }
            candidates.append(displayID)
        }

        func appendMirroredDisplays(for displayID: CGDirectDisplayID) {
            let mirroredSource = CGDisplayMirrorsDisplay(displayID)
            if mirroredSource != 0 {
                append(mirroredSource)
            }

            for display in displays where CGDisplayMirrorsDisplay(display.id) == displayID {
                append(display.id)
            }
        }

        if let displayID = primaryDisplayIDUnderMouse() {
            append(displayID)
            appendMirroredDisplays(for: displayID)
        }

        for point in mousePointCandidates(appKitPoint: mouseLocation) {
            var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
            var displayCount: UInt32 = 0
            if CGGetDisplaysWithPoint(point, UInt32(displayIDs.count), &displayIDs, &displayCount) == .success, displayCount > 0 {
                for displayID in displayIDs.prefix(Int(displayCount)) {
                    append(displayID)
                    appendMirroredDisplays(for: displayID)
                }
            }

            for display in displays where CGDisplayBounds(display.id).contains(point) {
                append(display.id)
                appendMirroredDisplays(for: display.id)
            }
        }

        return candidates
    }

    private func mousePointCandidates(appKitPoint: CGPoint) -> [CGPoint] {
        var points = [appKitPoint]
        if let eventLocation = CGEvent(source: nil)?.location {
            points.append(eventLocation)
        }

        let frames = NSScreen.screens.map(\.frame)
        if let minY = frames.map(\.minY).min(),
           let maxY = frames.map(\.maxY).max() {
            points.append(CGPoint(x: appKitPoint.x, y: minY + maxY - appKitPoint.y))
        }

        var unique: [CGPoint] = []
        for point in points where !unique.contains(where: { abs($0.x - point.x) < 0.5 && abs($0.y - point.y) < 0.5 }) {
            unique.append(point)
        }
        return unique
    }

    func value(for control: DisplayControlKind, displayID: CGDirectDisplayID) -> Double {
        if let pendingValue = pendingValues[displayID]?[control] {
            return pendingValue
        }

        if let display = displays.first(where: { $0.id == displayID }) {
            return display.value(for: control)
        }

        return fallbackValues[displayID]?[control] ?? control.defaultValue
    }

    func setValueAsync(_ value: Double, for control: DisplayControlKind, displayID: CGDirectDisplayID) {
        setValue(
            value,
            for: control,
            displayID: displayID,
            mode: .coalesced,
            markUnsupportedOnFailure: true
        )
    }

    func setKeyboardBrightnessValue(_ value: Double, displayID: CGDirectDisplayID) {
        setValue(
            value,
            for: .brightness,
            displayID: displayID,
            mode: .ordered,
            markUnsupportedOnFailure: false
        )
    }

    private func setValue(
        _ value: Double,
        for control: DisplayControlKind,
        displayID: CGDirectDisplayID,
        mode: DisplayWriteMode,
        markUnsupportedOnFailure: Bool
    ) {
        guard !isSystemSleeping else { return }
        if displays.first(where: { $0.id == displayID })?.isBuiltIn == true {
            cancelBuiltInRecovery()
        }
        let clampedValue = min(100, max(0, value))
        service.softwareDimmingEnabled = settings?.displaySoftwareDimmingEnabled ?? true
        guard let display = displays.first(where: { $0.id == displayID }) else {
            AppLogger.ui.error("Display not found for setValue: \(displayID)")
            return
        }
        guard display.supports(control) else {
            AppLogger.ui.error("Display \(displayID) does not support control: \(control.storageKey, privacy: .public)")
            return
        }

        let key = ControlKey(displayID: displayID, control: control)
        nextWriteSequence &+= 1
        let sequence = nextWriteSequence
        let generation = writeLifecycleGeneration
        latestWriteSequences[key] = sequence
        pendingValues[displayID, default: [:]][control] = clampedValue
        worker.setValue(
            clampedValue,
            for: key,
            sequence: sequence,
            mode: mode,
            performWrite: { [service, display] value in
                service.setValue(value, for: key.control, display: display)
            }
        ) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, generation == self.writeLifecycleGeneration,
                      self.latestWriteSequences[result.key] != nil else { return }
                self.handleWriteResult(result, markUnsupportedOnFailure: markUnsupportedOnFailure)
            }
        }
    }

    private func retireDisplayState(_ removed: Set<CGDirectDisplayID>) {
        worker.cancelPendingWrites(for: removed)
        for id in removed {
            fallbackValues[id] = nil
            pendingValues[id] = nil
        }
        recentWrittenValues = recentWrittenValues.filter { !removed.contains($0.key.displayID) }
        latestWriteSequences = latestWriteSequences.filter { !removed.contains($0.key.displayID) }
        latestConfirmedWriteSequences = latestConfirmedWriteSequences.filter { !removed.contains($0.key.displayID) }
        displayModeFailureIDs.subtract(removed)
    }

    private func seedFallbackValues(for display: ControlledDisplay) {
        fallbackValues[display.id] = [
            .brightness: display.brightness,
            .volume: display.volume,
            .contrast: display.contrast
        ]
    }

    private func mergedDisplayValues(for display: ControlledDisplay) -> ControlledDisplay {
        pruneExpiredRecentValues()
        var mergedDisplay = display
        if display.usesNativeBrightness,
           !display.supportsBrightness,
           let previousDisplay = displays.first(where: { $0.id == display.id }),
           previousDisplay.usesNativeBrightness,
           previousDisplay.supportsBrightness {
            // A transient DisplayServices read failure must not replace the
            // last confirmed system brightness with the placeholder default.
            mergedDisplay.brightness = previousDisplay.brightness
            mergedDisplay.supportsBrightness = true
            mergedDisplay.brightnessUnavailableReason = nil
        }
        for control in DisplayControlKind.allCases {
            let key = ControlKey(displayID: display.id, control: control)
            if let pendingValue = pendingValues[display.id]?[control] {
                mergedDisplay.setValue(pendingValue, for: control)
            } else if let recentValue = recentWrittenValues[key] {
                mergedDisplay.setValue(recentValue.value, for: control)
            }
        }
        return mergedDisplay
    }

    private func pruneExpiredRecentValues() {
        let now = Date()
        recentWrittenValues = recentWrittenValues.filter { (0..<3).contains(now.timeIntervalSince($0.value.date)) }
    }

    private func updateLocalValue(_ value: Double, for control: DisplayControlKind, displayID: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == displayID }) else {
            return
        }
        guard DisplayValueChangePolicy.shouldPublish(
            current: displays[index].value(for: control),
            next: value
        ) else {
            return
        }

        displays[index].setValue(value, for: control)
    }

    private var activeControls: Set<DisplayControlKind> {
        controlDemand.activeControls
    }

    private func configureNativeBrightnessSync() {
        guard !isSystemSleeping else { stopNativeBrightnessSync(); return }
        guard DisplayNativeBrightnessSyncPolicy.shouldRun(
            panelVisible: controlDemand.nativeBrightnessSyncActive || controlDemand.panelControlsActive,
            moduleVisible: true,
            brightnessControlEnabled: controlDemand.activeControls.contains(.brightness),
            hasNativeBrightnessDisplay: displays.contains {
                $0.usesNativeBrightness && $0.supportsBrightness
            }
        ) else {
            stopNativeBrightnessSync()
            return
        }
        guard nativeBrightnessSyncTask == nil else { return }

        nativeBrightnessSyncGeneration &+= 1
        let generation = nativeBrightnessSyncGeneration
        nativeBrightnessSyncTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.syncNativeBrightness(generation: generation)
                do {
                    try await Task.sleep(
                        for: .milliseconds(
                            DisplayNativeBrightnessSyncPolicy.intervalMilliseconds
                        )
                    )
                } catch {
                    break
                }
            }
        }
    }

    private func stopNativeBrightnessSync() {
        nativeBrightnessSyncTask?.cancel()
        nativeBrightnessSyncTask = nil
        nativeBrightnessSyncGeneration &+= 1
        nativeBrightnessReadsInFlight.removeAll()
    }

    private func syncNativeBrightness(generation: Int) {
        guard generation == nativeBrightnessSyncGeneration else { return }

        let displayIDs = displays.compactMap { display -> CGDirectDisplayID? in
            guard display.usesNativeBrightness,
                  display.supportsBrightness,
                  !builtInBlackoutDisplayIDs.contains(display.id),
                  pendingValues[display.id]?[.brightness] == nil,
                  !nativeBrightnessReadsInFlight.contains(display.id)
            else {
                return nil
            }
            return display.id
        }

        for displayID in displayIDs {
            nativeBrightnessReadsInFlight.insert(displayID)
            worker.readNativeBrightness(
                displayID: displayID,
                performRead: { [service] in
                    service.nativeBrightness(displayID: displayID)
                }
            ) { [self] value in
                Task { @MainActor [self] in
                    guard generation == self.nativeBrightnessSyncGeneration else {
                        return
                    }
                    self.nativeBrightnessReadsInFlight.remove(displayID)
                    guard let value,
                          self.pendingValues[displayID]?[.brightness] == nil
                    else {
                        return
                    }

                    let key = ControlKey(displayID: displayID, control: .brightness)
                    self.recentWrittenValues[key] = nil
                    self.updateLocalValue(value, for: .brightness, displayID: displayID)
                    self.fallbackValues[displayID, default: [:]][.brightness] = value
                }
            }
        }
    }

    private func handleWriteResult(_ result: DisplayWriteResult, markUnsupportedOnFailure: Bool) {
        guard !isSystemSleeping else { return }
        let isCurrentResult = latestWriteSequences[result.key] == result.sequence

        let latestConfirmedSequence = latestConfirmedWriteSequences[result.key] ?? 0
        if result.success, result.sequence >= latestConfirmedSequence {
            latestConfirmedWriteSequences[result.key] = result.sequence
            updateLocalValue(result.value, for: result.key.control, displayID: result.key.displayID)
            fallbackValues[result.key.displayID, default: [:]][result.key.control] = result.value
            recentWrittenValues[result.key] = RecentDisplayValue(value: result.value, date: Date())
            AppLogger.ui.debug(
                "Write succeeded for display \(result.key.displayID), control: \(result.key.control.storageKey, privacy: .public), current: \(isCurrentResult, privacy: .public)"
            )
        } else if result.success {
            AppLogger.ui.debug(
                "Ignored out-of-order confirmed write for display \(result.key.displayID), control: \(result.key.control.storageKey, privacy: .public)"
            )
        } else {
            AppLogger.ui.error("Write failed for display \(result.key.displayID), control: \(result.key.control.storageKey, privacy: .public)")
            if isCurrentResult, markUnsupportedOnFailure {
                markControlUnsupported(result.key.control, displayID: result.key.displayID)
            }
        }

        guard isCurrentResult else {
            return
        }

        latestWriteSequences[result.key] = nil
        pendingValues[result.key.displayID]?[result.key.control] = nil
        if pendingValues[result.key.displayID]?.isEmpty == true {
            pendingValues[result.key.displayID] = nil
        }
    }

    private func syncSoftwareDimming() {
        service.softwareDimmingEnabled = settings?.displaySoftwareDimmingEnabled ?? true
        guard service.softwareDimmingEnabled else {
            service.clearSoftwareDimming()
            return
        }
        service.syncSoftwareDimming(for: displays)
    }

    private func syncBuiltInBlackouts() {
        guard !isSystemSleeping else { return }
        guard !builtInDisconnectRecoveryPending else { return }
        guard !topologyMaintenanceCoordinator.isRunning else { return }
        let externalDisplays = displays.filter { !$0.isBuiltIn }
        if externalDisplays.isEmpty,
           isBuiltInBlackoutDesired,
           builtInBlackoutDisplayIDs.isEmpty {
            let builtInDisplayIsOffline = service.hasOfflineCachedBuiltInDisplay()
            if BuiltInBlackoutIntentPolicy.shouldSuspendForMissingExternal(
                externalDisplayCount: 0,
                blackoutDesired: true,
                isolatedDisplayCount: 0,
                builtInDisplayIsOffline: builtInDisplayIsOffline
            ) {
                builtInBlackoutSuspendedForMissingExternal = true
                return
            }
        }
        guard !BuiltInDisplayRestorePolicy.shouldRestore(
            externalDisplayCount: externalDisplays.count,
            blackoutDesired: isBuiltInBlackoutDesired,
            isolatedDisplayCount: builtInBlackoutDisplayIDs.count
        ) else {
            guard !builtInBlackoutOperationPending else { return }
            AppLogger.ui.notice("No external display remains; restoring the built-in display")
            recoverBuiltInDisplayAfterExternalDisconnect(triggerDisplayID: 0)
            return
        }
        builtInBlackoutSuspendedForMissingExternal = false
        if isBuiltInBlackoutDesired {
            for display in displays where display.isBuiltIn {
                let needsIsolationMaintenance = !service.hasSettledBuiltInBlackout(
                    displayID: display.id
                )
                if (!builtInBlackoutDisplayIDs.contains(display.id) || needsIsolationMaintenance),
                   !builtInBlackoutOperationPending {
                    builtInBlackoutOperationPending = true
                    worker.setBuiltInBlackout(
                        true,
                        display: display,
                        displays: displays,
                        service: service
                    ) { [self] succeeded in
                        Task { @MainActor [self] in
                            self.builtInBlackoutOperationPending = false
                            self.builtInBlackoutActionFailed = !succeeded
                            guard BuiltInBlackoutMaintenancePolicy.action(
                                afterAttemptSucceeded: succeeded
                            ) == .recordIsolation else {
                                self.builtInBlackoutDisplayIDs.remove(display.id)
                                AppLogger.ui.error(
                                    "Automatic built-in display blackout failed; preserving user intent for retry"
                                )
                                self.topologyMaintenanceCoordinator
                                    .requestExternalConnectionMaintenance()
                                return
                            }
                            self.cachedBuiltInDisplay = display
                            self.builtInBlackoutSuspendedForMissingExternal = false
                            self.builtInBlackoutDisplayIDs.insert(display.id)
                            self.scheduleRefresh(delay: 0.15)
                        }
                    }
                }
            }
        }
    }

    private func recoverBuiltInDisplayAfterExternalDisconnect(
        triggerDisplayID: CGDirectDisplayID,
        forceRestore: Bool = false
    ) {
        guard !isSystemSleeping else { return }
        guard forceRestore ? requiresPhysicalBuiltInRestore : needsBuiltInDisconnectRecovery else {
            return
        }
        guard !builtInDisconnectRecoveryPending,
              !builtInBlackoutOperationPending
        else {
            return
        }

        builtInDisconnectRecoveryPending = true
        let generation = recoveryGeneration
        if triggerDisplayID != 0 {
            AppLogger.ui.notice(
                "Display removal detected for ID \(triggerDisplayID); checking emergency built-in restore"
            )
        }

        worker.restoreBuiltInAfterExternalDisconnect(
            brightnessPercent: BuiltInDisplayRestorePolicy.disconnectedExternalBrightness,
            forceRestore: forceRestore,
            service: service
        ) { [self] result in
            Task { @MainActor [self] in
                guard generation == self.recoveryGeneration, !self.isSystemSleeping else { return }
                self.builtInDisconnectRecoveryPending = false

                switch result {
                case .cancelled:
                    return
                case .externalDisplayPresent:
                    if triggerDisplayID != 0 {
                        AppLogger.ui.debug("Skipped emergency built-in restore because an external display remains")
                    }
                    return
                case let .restored(displayID):
                    self.wakeRefreshGeneration &+= 1
                    self.builtInBlackoutActionFailed = false
                    self.fallbackValues[displayID, default: [:]][.brightness] =
                        BuiltInDisplayRestorePolicy.disconnectedExternalBrightness
                    if var cachedBuiltInDisplay = self.cachedBuiltInDisplay,
                       cachedBuiltInDisplay.id == displayID {
                        cachedBuiltInDisplay.brightness = BuiltInDisplayRestorePolicy.disconnectedExternalBrightness
                        cachedBuiltInDisplay.supportsBrightness = true
                        cachedBuiltInDisplay.brightnessUnavailableReason = nil
                        self.cachedBuiltInDisplay = cachedBuiltInDisplay
                    }
                    self.builtInBlackoutSuspendedForMissingExternal = self.isBuiltInBlackoutDesired
                    self.builtInBlackoutDisplayIDs.removeAll()
                    AppLogger.ui.notice(
                        "Restored built-in display ID \(displayID) at 35 percent after external disconnect"
                    )
                case let .brightnessPending(displayID):
                    self.wakeRefreshGeneration &+= 1
                    AppLogger.ui.debug(
                        "Built-in display ID \(displayID) is online but its 35 percent brightness is still pending"
                    )
                case .builtInDisplayUnavailable:
                    self.wakeRefreshGeneration &+= 1
                    if triggerDisplayID != 0 {
                        AppLogger.ui.error("Emergency built-in restore could not resolve the built-in display ID")
                    }
                }
                self.scheduleRefresh(delay: 0.12)
            }
        }
    }

    private func cancelBuiltInRecovery() {
        recoveryGeneration &+= 1
        worker.cancelBuiltInRecovery()
        builtInDisconnectRecoveryPending = false
    }

    private func configureBuiltInDisconnectWatchdog() {
        guard needsBuiltInBlackoutMaintenance else {
            builtInDisconnectWatchdogGeneration &+= 1
            builtInDisconnectWatchdogTask?.cancel()
            builtInDisconnectWatchdogTask = nil
            return
        }
        guard builtInDisconnectWatchdogTask == nil else { return }

        builtInDisconnectWatchdogGeneration &+= 1
        let generation = builtInDisconnectWatchdogGeneration
        builtInDisconnectWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self,
                      self.builtInDisconnectWatchdogGeneration == generation,
                      self.needsBuiltInBlackoutMaintenance
                else {
                    break
                }
                guard BuiltInBlackoutMaintenancePolicy.shouldRunDisconnectRecovery(
                    isSystemSleeping: self.isSystemSleeping
                ) else {
                    try? await Task.sleep(
                        for: .seconds(BuiltInDisplayRestorePolicy.topologyWatchdogInterval)
                    )
                    continue
                }
                let externalServiceCount = await self.hardwareTopologyMonitor?.externalServiceCount()
                let builtInDisplayIsOffline = self.service.hasOfflineCachedBuiltInDisplay()
                let hasKnownExternalDisplay = externalServiceCount == nil
                    && self.service.hasUsableExternalDisplay()
                if !self.builtInDisconnectRecoveryPending,
                   DisplayHardwareDisconnectRecoveryPolicy.shouldAttemptWatchdogRecovery(
                       externalServiceCount: externalServiceCount,
                       builtInRestoreRequired: self.requiresPhysicalBuiltInRestore
                   ) {
                    let hardwareConfirmsNoExternal = DisplayHardwareDisconnectRecoveryPolicy.shouldForceRestore(
                        externalServiceCount: externalServiceCount,
                        isolatedDisplayCount: self.builtInBlackoutDisplayIDs.count,
                        builtInDisplayIsOffline: builtInDisplayIsOffline
                    )
                    self.recoverBuiltInDisplayAfterExternalDisconnect(
                        triggerDisplayID: 0,
                        forceRestore: hardwareConfirmsNoExternal
                    )
                } else if !self.builtInBlackoutOperationPending,
                          BuiltInBlackoutMaintenancePolicy.shouldReapplyUnexpectedRestore(
                              externalServiceCount: externalServiceCount,
                              hasKnownExternalDisplay: hasKnownExternalDisplay,
                              blackoutDesired: self.isBuiltInBlackoutDesired,
                              builtInDisplayIsOffline: builtInDisplayIsOffline
                          ) {
                    AppLogger.ui.notice(
                        "Built-in display unexpectedly restored while an external display remains; reapplying isolation"
                    )
                    self.topologyMaintenanceCoordinator.requestExternalConnectionMaintenance()
                }
                try? await Task.sleep(
                    for: .seconds(BuiltInDisplayRestorePolicy.topologyWatchdogInterval)
                )
            }
            if self?.builtInDisconnectWatchdogGeneration == generation {
                self?.builtInDisconnectWatchdogTask = nil
            }
        }
    }

    private func invalidateDisplayDiscovery(resetDDC: Bool = false) {
        worker.invalidateDiscoveryCache()
        if resetDDC {
            service.invalidateDDCServiceCache()
        }
    }

    private var needsBuiltInDisconnectRecovery: Bool {
        !builtInBlackoutSuspendedForMissingExternal
            && needsBuiltInBlackoutMaintenance
    }

    private var requiresPhysicalBuiltInRestore: Bool {
        !builtInBlackoutDisplayIDs.isEmpty || service.hasOfflineCachedBuiltInDisplay()
    }

    private func markControlUnsupported(_ control: DisplayControlKind, displayID: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == displayID }) else {
            return
        }

        displays[index].setSupported(false, for: control)
    }
}
