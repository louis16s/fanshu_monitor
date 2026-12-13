import Combine
import Foundation
import AppKit
import IOKit.ps
import OSLog

struct LockScreenAttemptTiming: Sendable {
    let pollInterval: Duration
    let maximumPollCount: Int
    let keyboardFallbackPoll: Int
    let retryDelay: TimeInterval

    nonisolated static let standard = LockScreenAttemptTiming(
        pollInterval: .milliseconds(250),
        maximumPollCount: 32,
        keyboardFallbackPoll: 4,
        retryDelay: 10
    )
}

enum LockScreenAttemptResult: Equatable, Sendable {
    case locked
    case failed
    case cancelled
}

enum LockScreenAttemptRunner {
    @MainActor
    static func run(
        timing: LockScreenAttemptTiming,
        requestNativeLock: @MainActor @Sendable () -> Bool,
        requestKeyboardLock: @MainActor @Sendable () -> Bool,
        sessionState: @MainActor @Sendable () -> SystemSessionState,
        shouldContinue: @MainActor @Sendable () -> Bool = { true },
        stillIdle: @MainActor @Sendable () -> Bool = { true }
    ) async -> LockScreenAttemptResult {
        guard !Task.isCancelled else { return .cancelled }
        if sessionState() == .locked { return .locked }
        guard shouldContinue(), stillIdle() else { return .cancelled }
        let nativeRequested = requestNativeLock()
        for poll in 0...timing.maximumPollCount {
            guard !Task.isCancelled else { return .cancelled }
            if sessionState() == .locked { return .locked }

            guard shouldContinue() else { return .cancelled }

            // Both immediate and delayed fallback pass through the same final check.
            if poll == (nativeRequested ? timing.keyboardFallbackPoll : 0) {
                // Only sample idle before sending input. A posted shortcut can reset it.
                guard stillIdle() else { return .cancelled }
                let latest = sessionState()
                if latest == .locked { return .locked }
                guard latest == .unlocked else { return .failed }
                if !requestKeyboardLock(), !nativeRequested { return .failed }
            }

            guard poll < timing.maximumPollCount else { break }
            do {
                try await Task.sleep(for: timing.pollInterval)
            } catch {
                return .cancelled
            }
        }
        return .failed
    }
}

struct LockScreenSystemEnvironment {
    let readSettings: @MainActor () -> ScreenSaverLockBaseline
    let applySettings: @MainActor (Int?, Bool?, Int?) -> Bool
    let prepareIdleLockFallback: @MainActor (Int) -> Bool
    let idleLockFallbackMatches: @MainActor (Int) -> Bool
    let restoreSettings: @MainActor (ScreenSaverLockBaseline) -> Bool
    let acquireDisplaySleepAssertion: @MainActor () -> Bool
    let releaseDisplaySleepAssertion: @MainActor () -> Void

    @MainActor
    static func live() -> LockScreenSystemEnvironment {
        let assertion = IdleDisplaySleepAssertion()
        return LockScreenSystemEnvironment(
            readSettings: ScreenSaverLockPreferences.read,
            applySettings: { idleSeconds, requirePassword, delay in
                ScreenSaverLockPreferences.applyChanges(
                    idleSeconds: idleSeconds,
                    requirePassword: requirePassword,
                    passwordDelaySeconds: delay
                )
            },
            prepareIdleLockFallback: ScreenSaverLockPreferences.prepareDirectLockFallback,
            idleLockFallbackMatches: ScreenSaverLockPreferences.directLockFallbackMatches,
            restoreSettings: ScreenSaverLockPreferences.restore,
            acquireDisplaySleepAssertion: { assertion.acquire() },
            releaseDisplaySleepAssertion: { assertion.release() }
        )
    }
}

@MainActor
final class LockScreenPolicyController: ObservableObject {
    @Published private(set) var activePolicy: LockScreenPolicy?
    @Published private(set) var nextTransition: Date?
    @Published private(set) var status = LockScreenPolicyStatus.disabled
    @Published private(set) var systemSettings: ScreenSaverLockBaseline
    var statusText: String { status.text }

    private weak var settings: MonitorSettings?
    private var cancellables = Set<AnyCancellable>()
    private let systemObserver: LockScreenSystemObserver
    private let nowProvider: @MainActor @Sendable () -> Date
    private var transitionTimer: Timer?
    private var idleLockTimer: Timer?
    private(set) var lockAttemptTask: Task<Void, Never>?
    private(set) var recoveryTask: Task<Void, Never>?
    private(set) var environmentMaintenanceTimer: Timer?
    private(set) var baselineRestoreRetryTimer: Timer?
    private var baselineIsRestored = false
    private var didRequestLockForCurrentIdlePeriod = false
    private let idleSecondsProvider: @MainActor @Sendable () -> TimeInterval
    private let requestNativeLock: @MainActor @Sendable () -> Bool
    private let requestKeyboardLock: @MainActor @Sendable () -> Bool
    private let sessionState: @MainActor @Sendable () -> SystemSessionState
    private let powerSourceProvider: @MainActor @Sendable () -> SystemPowerSourceState
    private let attemptTiming: LockScreenAttemptTiming
    private let recoveryDelay: Duration
    private let baselineRestoreRetryInterval: TimeInterval
    private let environment: LockScreenSystemEnvironment
    private var isSleeping = false
    private var screensSleeping = false
    private var awaitingConsole = false
    private var isSessionActive = true

    private func checkedSessionState() -> SystemSessionState {
        let state = sessionState()
        if state == .locked { return .locked }
        guard !isSleeping, !screensSleeping, isSessionActive else { return .unknown }
        return state
    }

    private func requireAwakeConsole() -> Bool {
        switch checkedSessionState() {
        case .unlocked:
            awaitingConsole = false
            return true
        case .locked:
            markSessionLocked()
        case .unknown, .displayOff:
            awaitingConsole = true
            pausePolicy()
            status = .sessionInactive
        }
        return false
    }

    init(
        idleSecondsProvider: @escaping @MainActor @Sendable () -> TimeInterval = SystemIdleTime.secondsSinceLastInput,
        requestNativeLock: @escaping @MainActor @Sendable () -> Bool = DirectScreenLocker.requestNativeLock,
        requestKeyboardLock: @escaping @MainActor @Sendable () -> Bool = DirectScreenLocker.requestKeyboardLock,
        sessionState: @escaping @MainActor @Sendable () -> SystemSessionState = SystemSessionState.current,
        powerSourceProvider: @escaping @MainActor @Sendable () -> SystemPowerSourceState = SystemPowerSource.currentState,
        attemptTiming: LockScreenAttemptTiming = .standard,
        recoveryDelay: Duration = .seconds(1),
        baselineRestoreRetryInterval: TimeInterval = 60,
        environment: LockScreenSystemEnvironment? = nil,
        systemObserver: LockScreenSystemObserver? = nil,
        nowProvider: @escaping @MainActor @Sendable () -> Date = { Date() }
    ) {
        let resolvedEnvironment = environment ?? .live()
        self.idleSecondsProvider = idleSecondsProvider
        self.requestNativeLock = requestNativeLock
        self.requestKeyboardLock = requestKeyboardLock
        self.sessionState = sessionState
        self.powerSourceProvider = powerSourceProvider
        self.attemptTiming = attemptTiming
        self.recoveryDelay = recoveryDelay
        self.baselineRestoreRetryInterval = baselineRestoreRetryInterval
        self.environment = resolvedEnvironment
        self.systemObserver = systemObserver ?? LockScreenSystemObserver()
        self.nowProvider = nowProvider
        systemSettings = resolvedEnvironment.readSettings()
    }

    func configure(settings: MonitorSettings) {
        tearDown()
        activePolicy = nil
        didRequestLockForCurrentIdlePeriod = false
        baselineIsRestored = false
        self.settings = settings
        AppLogger.lockScreen.notice(
            "Lock policy controller configured; enabled: \(settings.lockScreenPoliciesEnabled, privacy: .public)"
        )

        settings.$lockScreenPoliciesEnabled
        .dropFirst()
        .sink { [weak self, weak settings] enabled in
            guard let self, let settings else { return }
            if enabled {
                DispatchQueue.main.async { [weak self, weak settings] in
                    guard let self, let settings, self.settings === settings,
                          settings.lockScreenPoliciesEnabled else { return }
                    self.reevaluate()
                }
            } else {
                self.deactivatePolicies(using: settings)
            }
        }
        .store(in: &cancellables)

        settings.$lockScreenPolicies
        .dropFirst()
        .debounce(for: .milliseconds(120), scheduler: DispatchQueue.main)
        .sink { [weak self] _ in self?.reevaluate() }
        .store(in: &cancellables)

        reevaluate()
    }

    func lockNow() {
        guard sessionState() != .locked else {
            markSessionLocked()
            return
        }

        cancelLockAttempt()
        status = .locking
        lockAttemptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await LockScreenAttemptRunner.run(
                timing: self.attemptTiming,
                requestNativeLock: self.requestNativeLock,
                requestKeyboardLock: self.requestKeyboardLock,
                sessionState: self.checkedSessionState
            )
            guard !Task.isCancelled else { return }

            switch result {
            case .locked:
                self.markSessionLocked()
            case .failed:
                guard self.status == .locking else { return }
                self.lockAttemptTask = nil
                if self.settings?.lockScreenPoliciesEnabled == true, !self.requireAwakeConsole() { return }
                self.status = .lockFailed
                AppLogger.lockScreen.error("Manual lock request was not confirmed")
            case .cancelled:
                break
            }
        }
    }

    func restoreOriginalSettings() {
        guard let settings else { return }
        cancelIdleLockTimer()
        cancelLockAttempt()
        cancelRecoveryTask()
        stopDirectLockEnvironment()
        let restored = restoreBaseline(using: settings)
        settings.lockScreenPoliciesEnabled = false
        activePolicy = nil
        nextTransition = nil
        if restored { status = .restored }
        refreshSystemSettings()
    }

    func refreshSystemSettings() {
        systemSettings = environment.readSettings()
    }

    func applySystemSettings(
        idleMinutes: Int?,
        requirePassword: Bool?,
        passwordDelaySeconds: Int?
    ) {
        guard let settings else { return }
        guard idleMinutes != nil || requirePassword != nil || passwordDelaySeconds != nil else { return }
        guard !settings.lockScreenPoliciesEnabled else {
            status = .systemSettingsBlocked
            return
        }

        guard settings.lockScreenBaseline == nil || restoreBaseline(using: settings) else {
            return
        }

        let succeeded = environment.applySettings(
            idleMinutes.map { min(1_440, max(0, $0)) * 60 },
            requirePassword,
            passwordDelaySeconds.map { min(86_400, max(0, $0)) }
        )
        refreshSystemSettings()
        if succeeded {
            settings.lockScreenBaseline = nil
            status = .systemSettingsChanged
        } else {
            status = .environmentFailed(reason: "无法保存系统锁屏设置")
            AppLogger.lockScreen.error("System lock preferences failed read-back verification")
        }
    }

    func reevaluate(now suppliedNow: Date? = nil) {
        let now = suppliedNow ?? nowProvider()
        guard let settings else { return }

        guard settings.lockScreenPoliciesEnabled else {
            deactivatePolicies(using: settings)
            return
        }
        setSystemEventObserving(true)
        guard !isSleeping, !screensSleeping, isSessionActive, recoveryTask == nil,
              requireAwakeConsole() else { return }
        setPowerSourceObserving(true)

        let powerSource = powerSourceProvider()
        let resolution = LockScreenPolicyResolver.resolve(
            policies: settings.lockScreenPolicies,
            at: now,
            powerSource: powerSource
        )
        let enabledPolicies = settings.lockScreenPolicies.filter(\.isEnabled)
        guard let policy = resolution.selectedPolicy else {
            cancelIdleLockTimer()
            cancelLockAttempt()
            stopDirectLockEnvironment()
            didRequestLockForCurrentIdlePeriod = false
            let restored = restoreBaseline(using: settings)
            activePolicy = nil
            if restored, enabledPolicies.isEmpty {
                status = .noRules
            } else if restored, let waitingPolicy = resolution.waitingPolicy {
                status = powerSource == .unknown
                    ? .waitingForPowerSource
                    : .waitingForPower(waitingPolicy.powerCondition)
            } else if restored, let next = enabledPolicies
                .flatMap({ $0.transitionDates(after: now) })
                .min() {
                status = .waiting(nextTransition: next)
            } else if restored {
                status = .waiting(nextTransition: nil)
            }
            scheduleNextTransition(after: now, policies: enabledPolicies)
            return
        }

        cancelBaselineRestoreRetry()
        captureBaselineIfNeeded(using: settings)
        if activePolicy != policy {
            cancelIdleLockTimer()
            cancelLockAttempt()
            didRequestLockForCurrentIdlePeriod = false
            environmentMaintenanceTimer?.invalidate()
            environmentMaintenanceTimer = nil
        }
        activePolicy = policy
        baselineIsRestored = false
        guard maintainDirectLockEnvironment(for: policy) else { return }
        if lockAttemptTask == nil,
           !status.isEnvironmentFailure {
            status = .active(timeRange: policy.timeRangeText, idleMinutes: policy.idleMinutes)
        }
        scheduleNextTransition(after: now, policies: enabledPolicies)
        scheduleIdleLock(for: policy)
    }

    private func scheduleNextTransition(after date: Date, policies: [LockScreenPolicy]) {
        let transition = policies
            .flatMap { $0.transitionDates(after: date) }
            .min()
        guard transition != nextTransition || transitionTimer == nil else { return }

        transitionTimer?.invalidate()
        nextTransition = transition
        guard let transition else { return }

        let interval = max(1, transition.timeIntervalSince(date) + 0.5)
        transitionTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.reevaluate() }
        }
    }

    private func captureBaselineIfNeeded(using settings: MonitorSettings) {
        guard settings.lockScreenBaseline == nil else { return }
        settings.lockScreenBaseline = environment.readSettings()
        baselineIsRestored = false
    }

    private func deactivatePolicies(using settings: MonitorSettings) {
        // Keep the matching wake notification while paused. A settings toggle
        // is not evidence that the system or display woke up.
        if !isSleeping && !screensSleeping {
            setSystemEventObserving(false)
            isSessionActive = true
        }
        awaitingConsole = false
        cancelIdleLockTimer()
        cancelLockAttempt()
        cancelRecoveryTask()
        stopDirectLockEnvironment()
        didRequestLockForCurrentIdlePeriod = false
        let restored = restoreBaseline(using: settings)
        activePolicy = nil
        cancelTransitionTimer()
        if restored { status = .disabled }
    }

    private func scheduleIdleLock(for policy: LockScreenPolicy) {
        cancelIdleLockTimer()
        guard requireAwakeConsole() else { return }
        let threshold = TimeInterval(policy.idleMinutes * 60)
        let sample = idleSecondsProvider()
        let idleSeconds = sample.isFinite ? max(0, sample) : 0

        if idleSeconds >= threshold {
            guard !didRequestLockForCurrentIdlePeriod else { return }
            didRequestLockForCurrentIdlePeriod = true
            status = .locking
            startLockAttempt(for: policy.id)
            return
        }

        didRequestLockForCurrentIdlePeriod = false
        scheduleIdleLockRetry(after: DirectLockSchedule.remainingDelay(
            idleSeconds: idleSeconds,
            threshold: threshold
        ))
    }

    private func scheduleIdleLockRetry(after delay: TimeInterval) {
        idleLockTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleIdleDeadline() }
        }
    }

    private func cancelIdleLockTimer() {
        idleLockTimer?.invalidate()
        idleLockTimer = nil
    }

    func handleIdleDeadline() {
        reevaluate()
    }

    private func canContinueLockAttempt(for policy: LockScreenPolicy) -> Bool {
        guard let settings, settings.lockScreenPoliciesEnabled,
              status == .locking, checkedSessionState() == .unlocked else { return false }
        let selected = LockScreenPolicyResolver.resolve(
            policies: settings.lockScreenPolicies,
            at: nowProvider(),
            powerSource: powerSourceProvider()
        ).selectedPolicy
        return selected == policy
    }

    private func startLockAttempt(for policyID: LockScreenPolicy.ID) {
        cancelLockAttempt()
        guard let policy = activePolicy, policy.id == policyID else { return }
        lockAttemptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await LockScreenAttemptRunner.run(
                timing: self.attemptTiming,
                requestNativeLock: self.requestNativeLock,
                requestKeyboardLock: self.requestKeyboardLock,
                sessionState: self.checkedSessionState,
                shouldContinue: { [weak self] in
                    self?.canContinueLockAttempt(for: policy) == true
                },
                stillIdle: {
                    let idle = self.idleSecondsProvider()
                    return idle.isFinite && idle >= TimeInterval(policy.idleMinutes * 60)
                }
            )
            guard !Task.isCancelled,
                  self.activePolicy?.id == policyID,
                  self.status == .locking else {
                return
            }

            switch result {
            case .locked:
                self.markSessionLocked()
            case .failed:
                self.lockAttemptTask = nil
                self.didRequestLockForCurrentIdlePeriod = false
                guard self.requireAwakeConsole() else { return }
                self.status = .lockFailed
                AppLogger.lockScreen.error("The system did not confirm the lock request")
                self.scheduleIdleLockRetry(after: self.attemptTiming.retryDelay)
            case .cancelled:
                self.lockAttemptTask = nil
                self.didRequestLockForCurrentIdlePeriod = false
                self.reevaluate()
            }
        }
    }

    private func cancelLockAttempt() {
        lockAttemptTask?.cancel()
        lockAttemptTask = nil
    }

    private func markSessionLocked() {
        pausePolicy()
        if settings?.lockScreenPoliciesEnabled == true { isSessionActive = false }
        status = .locked
        AppLogger.lockScreen.notice("System session lock confirmed")
    }

    private func maintainDirectLockEnvironment(for policy: LockScreenPolicy) -> Bool {
        guard requireAwakeConsole() else { return false }
        let fallbackIdleSeconds = min(86_400, policy.idleMinutes * 60 + 60)
        let screenSaverReady: Bool
        if environment.idleLockFallbackMatches(fallbackIdleSeconds) {
            screenSaverReady = true
        } else {
            guard requireAwakeConsole() else { return false }
            screenSaverReady = environment.prepareIdleLockFallback(fallbackIdleSeconds)
            refreshSystemSettings()
        }
        guard requireAwakeConsole() else { return false }
        let assertionReady = environment.acquireDisplaySleepAssertion()

        if !screenSaverReady {
            status = .environmentFailed(reason: "无法准备系统锁定保护，将自动重试")
            AppLogger.lockScreen.error("Unable to prepare the system idle-lock fallback")
        } else if !assertionReady {
            status = .environmentFailed(reason: "无法阻止显示器提前休眠，将自动重试")
            AppLogger.lockScreen.error("Unable to acquire the idle display sleep assertion")
        } else if case .environmentFailed = status, let policy = activePolicy {
            status = .active(timeRange: policy.timeRangeText, idleMinutes: policy.idleMinutes)
        }

        if environmentMaintenanceTimer == nil {
            environmentMaintenanceTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated { self?.handleMaintenance(timer) }
            }
        }
        return true
    }

    func handleMaintenance(_ timer: Timer) {
        guard timer === environmentMaintenanceTimer, let settings, settings.lockScreenPoliciesEnabled,
              let policy = activePolicy, requireAwakeConsole() else { return }
        // A pending edit or boundary belongs to the next policy evaluation.
        guard LockScreenPolicyResolver.resolve(
            policies: settings.lockScreenPolicies, at: nowProvider(), powerSource: powerSourceProvider()
        ).selectedPolicy == policy else { return }
        _ = maintainDirectLockEnvironment(for: policy)
    }

    private func stopDirectLockEnvironment() {
        environmentMaintenanceTimer?.invalidate()
        environmentMaintenanceTimer = nil
        environment.releaseDisplaySleepAssertion()
    }

    @discardableResult
    private func restoreBaseline(using settings: MonitorSettings, clear: Bool = true) -> Bool {
        guard let baseline = settings.lockScreenBaseline else {
            cancelBaselineRestoreRetry()
            return true
        }
        if !baselineIsRestored {
            guard environment.restoreSettings(baseline) else {
                status = .environmentFailed(reason: "无法恢复系统原设置")
                AppLogger.lockScreen.error("Unable to restore the original system lock preferences")
                scheduleBaselineRestoreRetry()
                return false
            }
            baselineIsRestored = true
        }
        cancelBaselineRestoreRetry()
        if clear {
            settings.lockScreenBaseline = nil
        }
        return true
    }

    private func scheduleBaselineRestoreRetry() {
        guard baselineRestoreRetryTimer == nil else { return }
        baselineRestoreRetryTimer = Timer.scheduledTimer(
            withTimeInterval: baselineRestoreRetryInterval,
            repeats: false
        ) { [weak self] timer in
            MainActor.assumeIsolated { self?.handleRestoreRetry(timer) }
        }
        baselineRestoreRetryTimer?.tolerance = min(5, baselineRestoreRetryInterval * 0.2)
    }

    func handleRestoreRetry(_ timer: Timer) {
        guard timer === baselineRestoreRetryTimer, let settings else { return }
        cancelBaselineRestoreRetry()
        // An enabled policy owns the decision to restore, including during debounce.
        if settings.lockScreenPoliciesEnabled {
            guard !isSleeping, !screensSleeping, recoveryTask == nil else { return }
            if !isSessionActive {
                if status != .locked, restoreBaseline(using: settings) { status = .sessionInactive }
            } else if LockScreenPolicyResolver.resolve(
                policies: settings.lockScreenPolicies, at: nowProvider(), powerSource: powerSourceProvider()
            ).selectedPolicy == nil {
                reevaluate()
            }
        } else if restoreBaseline(using: settings) {
            status = .disabled
        }
    }

    private func cancelBaselineRestoreRetry() {
        baselineRestoreRetryTimer?.invalidate()
        baselineRestoreRetryTimer = nil
    }

    private func setSystemEventObserving(_ enabled: Bool) {
        guard enabled else {
            systemObserver.stop()
            return
        }

        systemObserver.start(using: LockScreenSystemObserver.Handlers(
            didWake: { [weak self] in self?.handleSystemDidWake() },
            willSleep: { [weak self] in self?.handleSystemWillSleep() },
            screensDidSleep: { [weak self] in self?.handleScreensDidSleep() },
            screensDidWake: { [weak self] in self?.handleScreensDidWake() },
            sessionBecameActive: { [weak self] in self?.handleSessionDidBecomeActive() },
            sessionResignedActive: { [weak self] in self?.handleSessionDidResignActive() },
            timeChanged: { [weak self] in self?.reevaluate() },
            screenLocked: { [weak self] in self?.handleScreenDidLock() },
            screenUnlocked: { [weak self] in self?.handleSessionDidBecomeActive() },
            sessionWatchdog: { [weak self] in self?.reconcileSessionState() },
            powerSourceChanged: { [weak self] in self?.reevaluate() },
        ))
    }

    private func setPowerSourceObserving(_ enabled: Bool) {
        systemObserver.setPowerSourceObserving(enabled)
    }

    func handleSystemWillSleep() {
        AppLogger.lockScreen.notice("System will sleep; pausing lock policy")
        isSleeping = true
        pausePolicy()
    }

    func handleScreensDidSleep() {
        screensSleeping = true
        pausePolicy()
    }

    func handleScreensDidWake() {
        screensSleeping = false
        guard !isSleeping, recoveryTask == nil else { return }
        reevaluate()
    }

    private func pausePolicy() {
        didRequestLockForCurrentIdlePeriod = false
        cancelRecoveryTask()
        cancelTransitionTimer()
        cancelIdleLockTimer()
        cancelLockAttempt()
        stopDirectLockEnvironment()
        setPowerSourceObserving(false)
    }

    func handleSystemDidWake() {
        AppLogger.lockScreen.notice("System did wake; scheduling lock policy recovery")
        isSleeping = false
        guard settings?.lockScreenPoliciesEnabled == true else {
            reevaluate()
            return
        }
        scheduleRecovery(after: recoveryDelay)
    }

    func handleSessionDidBecomeActive() {
        AppLogger.lockScreen.notice("User session became active; resuming lock policy")
        isSessionActive = true
        cancelLockAttempt()
        didRequestLockForCurrentIdlePeriod = false
        guard !isSleeping else {
            AppLogger.lockScreen.notice("Session activation deferred until system wake")
            return
        }
        guard recoveryTask == nil else { return }
        reevaluate()
    }

    func handleSessionDidResignActive() {
        AppLogger.lockScreen.notice("User session resigned active state")
        isSessionActive = false
        if sessionState() == .locked {
            markSessionLocked()
        } else {
            pausePolicy()
            if let settings, restoreBaseline(using: settings) {
                status = .sessionInactive
            }
        }
    }

    func handleScreenDidLock() {
        markSessionLocked()
    }

    func reconcileSessionState() {
        guard settings?.lockScreenPoliciesEnabled == true, !isSleeping, recoveryTask == nil else { return }
        switch sessionState() {
        case .locked:
            if status != .locked { markSessionLocked() }
        case .unlocked:
            guard !screensSleeping else { return }
            if status == .locked {
                handleSessionDidBecomeActive()
            } else if awaitingConsole && isSessionActive {
                reevaluate()
            }
        case .displayOff, .unknown:
            if isSessionActive && !screensSleeping && !awaitingConsole { _ = requireAwakeConsole() }
        }
    }

    func prepareForTermination() {
        tearDown()
        if let settings {
            restoreBaselineForTermination(using: settings)
        }
        settings = nil
    }

    private func restoreBaselineForTermination(using settings: MonitorSettings) {
        guard let baseline = settings.lockScreenBaseline else { return }
        guard environment.restoreSettings(baseline) else {
            AppLogger.lockScreen.error("Unable to restore system lock preferences before termination")
            return
        }
        settings.lockScreenBaseline = nil
        baselineIsRestored = true
    }

    private func scheduleRecovery(after delay: Duration) {
        cancelRecoveryTask()
        recoveryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.recoveryTask = nil
            guard !self.isSleeping else {
                AppLogger.lockScreen.notice("Lock policy recovery skipped while system is sleeping")
                return
            }
            guard self.isSessionActive, !self.screensSleeping else { return }
            AppLogger.lockScreen.notice("Lock policy recovery completed")
            self.reevaluate()
        }
    }

    private func cancelRecoveryTask() {
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    private func cancelTransitionTimer() {
        transitionTimer?.invalidate()
        transitionTimer = nil
        nextTransition = nil
    }

    private func tearDown() {
        cancelTransitionTimer()
        cancelIdleLockTimer()
        cancelLockAttempt()
        cancelRecoveryTask()
        cancelBaselineRestoreRetry()
        stopDirectLockEnvironment()
        systemObserver.stop()
        cancellables.removeAll()
    }

    deinit {
        transitionTimer?.invalidate()
        idleLockTimer?.invalidate()
        lockAttemptTask?.cancel()
        recoveryTask?.cancel()
        baselineRestoreRetryTimer?.invalidate()
        environmentMaintenanceTimer?.invalidate()
    }
}
