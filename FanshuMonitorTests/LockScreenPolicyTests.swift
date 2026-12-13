import Foundation
import Testing
@testable import FanshuMonitor

@MainActor
private final class LockAttemptProbe {
    var nativeRequests = 0
    var keyboardRequests = 0
    var isLocked = false
    var state: SystemSessionState = .unlocked

    func controller(native: @escaping @MainActor () -> Bool = { false }) -> LockScreenPolicyController {
        LockScreenPolicyController(
            idleSecondsProvider: { self.idleSeconds },
            requestNativeLock: { self.nativeRequests += 1; return native() },
            requestKeyboardLock: { self.keyboardRequests += 1; self.state = .locked; return true },
            sessionState: { self.state }, powerSourceProvider: { .connected },
            attemptTiming: .init(pollInterval: .zero, maximumPollCount: 2, keyboardFallbackPoll: 1, retryDelay: 10),
            recoveryDelay: .zero, environment: environment,
            systemObserver: LockScreenSystemObserver(observesSystemNotifications: false, powerObservationOverride: { _ in })
        )
    }
    var idleSeconds: TimeInterval = 0
    var screenSaverDisabled = false
    var fallbackIdleSeconds: Int?
    var screenSaverWriteSucceeds = true
    var assertionSucceeds = true
    var assertionAcquisitions = 0
    var assertionReleases = 0
    var restoreSucceeds = true
    var restoreRequests = 0
    var appliedSettings: [(Int?, Bool?, Int?)] = []
    var baseline = ScreenSaverLockBaseline(idleTime: 600, askForPassword: true, askForPasswordDelay: 0)
    var restoredBaseline: ScreenSaverLockBaseline?
    var powerSourceState = SystemPowerSourceState.connected

    var environment: LockScreenSystemEnvironment {
        LockScreenSystemEnvironment(
            readSettings: {
                guard self.screenSaverDisabled else { return self.baseline }
                return ScreenSaverLockBaseline(
                    idleTime: self.fallbackIdleSeconds,
                    askForPassword: true,
                    askForPasswordDelay: 0
                )
            },
            applySettings: { idleSeconds, requirePassword, delay in
                self.appliedSettings.append((idleSeconds, requirePassword, delay))
                return true
            },
            prepareIdleLockFallback: { idleSeconds in
                guard self.screenSaverWriteSucceeds else { return false }
                self.screenSaverDisabled = true
                self.fallbackIdleSeconds = idleSeconds
                return true
            },
            idleLockFallbackMatches: { idleSeconds in
                self.screenSaverDisabled && self.fallbackIdleSeconds == idleSeconds
            },
            restoreSettings: { baseline in
                self.restoreRequests += 1
                guard self.restoreSucceeds else { return false }
                self.restoredBaseline = baseline
                self.screenSaverDisabled = false
                self.fallbackIdleSeconds = nil
                return true
            },
            acquireDisplaySleepAssertion: {
                self.assertionAcquisitions += 1
                return self.assertionSucceeds
            },
            releaseDisplaySleepAssertion: {
                self.assertionReleases += 1
            }
        )
    }
}

@MainActor
struct LockScreenPolicyTests {
    @Test func systemEditPreservesBaselineWhenRestorationFails() {
        let probe = LockAttemptProbe()
        let suite = "LockScreenPolicyTests.pendingBaselineSystemEdit"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MonitorSettings(defaults: defaults)
        let controller = LockScreenPolicyController(environment: probe.environment)
        controller.configure(settings: settings)
        settings.lockScreenBaseline = probe.baseline
        probe.restoreSucceeds = false

        controller.applySystemSettings(idleMinutes: nil, requirePassword: false, passwordDelaySeconds: nil)

        #expect(settings.lockScreenBaseline == probe.baseline)
        #expect(probe.appliedSettings.isEmpty)
        #expect(controller.status == .environmentFailed(reason: "无法恢复系统原设置"))
        probe.restoreSucceeds = true
        controller.applySystemSettings(idleMinutes: nil, requirePassword: false, passwordDelaySeconds: nil)
        #expect(settings.lockScreenBaseline == nil)
        #expect(probe.appliedSettings.count == 1)
    }

    @Test func systemSettingsCanDisableScreensaverWithoutRewritingUntouchedValues() {
        let probe = LockAttemptProbe()
        let suite = "systemSettingsCanDisableScreensaverWithoutRewritingUntouchedValues"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        let controller = LockScreenPolicyController(environment: probe.environment)
        controller.configure(settings: settings)

        controller.applySystemSettings(idleMinutes: 0, requirePassword: nil, passwordDelaySeconds: nil)

        #expect(probe.appliedSettings.count == 1)
        #expect(probe.appliedSettings[0].0 == 0)
        #expect(probe.appliedSettings[0].1 == nil)
        #expect(probe.appliedSettings[0].2 == nil)
        defaults.removePersistentDomain(forName: suite)
    }

    @Test func powerObservationResumesAfterSleepAndUnlock() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: "powerObservationResumesAfterSleepAndUnlock")
        var observing = false
        let observer = LockScreenSystemObserver(observesSystemNotifications: false) { observing = $0 }
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 }, requestNativeLock: { false }, requestKeyboardLock: { false },
            sessionState: { probe.isLocked ? .locked : .unlocked }, powerSourceProvider: { .connected },
            recoveryDelay: .milliseconds(1), environment: probe.environment, systemObserver: observer
        )
        controller.configure(settings: settings)
        #expect(observing)
        controller.handleSystemWillSleep()
        #expect(!observing)
        controller.handleSystemDidWake()
        for _ in 0..<100 where !observing { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(observing)
        probe.isLocked = true
        controller.handleScreenDidLock()
        #expect(!observing)
        probe.isLocked = false
        controller.handleSessionDidBecomeActive()
        #expect(observing)
        settings.setLockScreenPoliciesEnabled(false)
    }

    @Test(arguments: [false, true]) func expiredIdleDeadlineAndFallbackDoNotLock(crossDay: Bool) async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: "expiredIdleDeadlineAndFallbackDoNotLock.\(crossDay)")
        let day = Calendar.current.startOfDay(for: Date())
        let startHour = crossDay ? 23 : 9
        let endDay = crossDay ? Calendar.current.date(byAdding: .day, value: 1, to: day)! : day
        let start = Calendar.current.date(bySettingHour: startHour, minute: 0, second: 0, of: day)!
        let end = Calendar.current.date(bySettingHour: crossDay ? 1 : 10, minute: 0, second: 0, of: endDay)!
        settings.updateLockScreenPolicy(id: settings.lockScreenPolicies[0].id) {
            $0.startMinutes = startHour * 60
            $0.endMinutes = (crossDay ? 25 : 10) * 60
        }
        var now = start
        let observer = LockScreenSystemObserver(observesSystemNotifications: false, powerObservationOverride: { _ in })
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: { probe.nativeRequests += 1; now = end; return true },
            requestKeyboardLock: { probe.keyboardRequests += 1; return true },
            sessionState: { .unlocked }, powerSourceProvider: { .connected },
            attemptTiming: testAttemptTiming, environment: probe.environment,
            systemObserver: observer, nowProvider: { now }
        )
        controller.configure(settings: settings)
        now = end
        probe.idleSeconds = 120
        controller.handleIdleDeadline()
        await Task.yield()
        #expect(probe.nativeRequests == 0)
        now = start
        controller.handleIdleDeadline()
        for _ in 0..<100 where probe.nativeRequests == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 0)
        #expect(controller.activePolicy == nil)
        settings.setLockScreenPoliciesEnabled(false)
    }

    @Test func idleDeadlineRechecksPowerBeforeRequestingLock() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: "idleDeadlineRechecksPowerBeforeRequestingLock")
        settings.updateLockScreenPolicy(id: settings.lockScreenPolicies[0].id) { $0.powerCondition = .connected }
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: { probe.nativeRequests += 1; return true },
            requestKeyboardLock: { probe.keyboardRequests += 1; return true },
            sessionState: { .unlocked }, powerSourceProvider: { probe.powerSourceState },
            environment: probe.environment,
            systemObserver: LockScreenSystemObserver(observesSystemNotifications: false, powerObservationOverride: { _ in })
        )
        controller.configure(settings: settings)
        probe.powerSourceState = .battery
        probe.idleSeconds = 120
        controller.handleIdleDeadline()
        await Task.yield()
        #expect(probe.nativeRequests == 0)
        #expect(probe.keyboardRequests == 0)
        #expect(controller.status == .waitingForPower(.connected))
        settings.setLockScreenPoliciesEnabled(false)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    @Test func everyDayPolicyMatchesWithinSameDayRange() {
        let policy = LockScreenPolicy(dayScope: .everyDay, startMinutes: 9 * 60, endMinutes: 18 * 60, idleMinutes: 10)

        #expect(policy.isActive(at: date(2026, 7, 13, 9, 0), calendar: calendar))
        #expect(policy.isActive(at: date(2026, 7, 13, 17, 59), calendar: calendar))
        #expect(!policy.isActive(at: date(2026, 7, 13, 18, 0), calendar: calendar))
    }

    @Test func lockScreenPowerConditionsMatchOnlyTheirSelectedSource() {
        #expect(LockScreenPowerCondition.any.matches(.unknown))
        #expect(LockScreenPowerCondition.connected.matches(.connected))
        #expect(!LockScreenPowerCondition.connected.matches(.battery))
        #expect(LockScreenPowerCondition.battery.matches(.battery))
        #expect(!LockScreenPowerCondition.battery.matches(.unknown))
    }

    @Test func resolverUsesTheStrictestMatchingPolicyInsteadOfArrayOrder() {
        let day = LockScreenPolicy(
            name: "白天",
            powerCondition: .battery,
            startMinutes: 7 * 60,
            endMinutes: 24 * 60,
            idleMinutes: 20
        )
        let strictDay = LockScreenPolicy(
            name: "时间段 1",
            powerCondition: .battery,
            startMinutes: 7 * 60,
            endMinutes: 24 * 60,
            idleMinutes: 5
        )
        let now = date(2026, 7, 13, 12, 0)

        let forward = LockScreenPolicyResolver.resolve(
            policies: [day, strictDay],
            at: now,
            powerSource: .battery,
            calendar: calendar
        )
        let reversed = LockScreenPolicyResolver.resolve(
            policies: [strictDay, day],
            at: now,
            powerSource: .battery,
            calendar: calendar
        )

        #expect(forward.selectedPolicy?.id == strictDay.id)
        #expect(reversed.selectedPolicy?.id == strictDay.id)
        #expect(forward.matchingPolicies.count == 2)
    }

    @Test func conflictDetectionMatchesScheduleAndPowerIntersections() {
        let night = LockScreenPolicy(
            name: "夜间",
            powerCondition: .any,
            startMinutes: 0,
            endMinutes: 7 * 60,
            idleMinutes: 5
        )
        let day = LockScreenPolicy(
            name: "白天",
            powerCondition: .battery,
            startMinutes: 7 * 60,
            endMinutes: 24 * 60,
            idleMinutes: 20
        )
        let duplicateDay = LockScreenPolicy(
            name: "时间段 1",
            powerCondition: .battery,
            startMinutes: 7 * 60,
            endMinutes: 24 * 60,
            idleMinutes: 5
        )
        let connectedDay = LockScreenPolicy(
            name: "接电白天",
            powerCondition: .connected,
            startMinutes: 7 * 60,
            endMinutes: 24 * 60,
            idleMinutes: 5
        )

        #expect(!LockScreenPolicyResolver.policiesOverlap(night, day))
        #expect(LockScreenPolicyResolver.policiesOverlap(day, duplicateDay))
        #expect(!LockScreenPolicyResolver.policiesOverlap(day, connectedDay))
        #expect(
            LockScreenPolicyResolver.conflictingPolicies(
                for: day,
                in: [night, day, duplicateDay, connectedDay]
            ).map(\.id) == [duplicateDay.id]
        )
    }

    @Test func conflictDetectionHandlesCrossMidnightAndWeekBoundary() {
        let saturdayNight = LockScreenPolicy(
            dayScope: .custom,
            customWeekdays: [7],
            powerCondition: .any,
            startMinutes: 23 * 60,
            endMinutes: 25 * 60,
            idleMinutes: 5
        )
        let sundayMorning = LockScreenPolicy(
            dayScope: .custom,
            customWeekdays: [1],
            powerCondition: .battery,
            startMinutes: 30,
            endMinutes: 2 * 60,
            idleMinutes: 10
        )
        let mondayMorning = LockScreenPolicy(
            dayScope: .custom,
            customWeekdays: [2],
            powerCondition: .battery,
            startMinutes: 30,
            endMinutes: 2 * 60,
            idleMinutes: 10
        )

        #expect(LockScreenPolicyResolver.policiesOverlap(saturdayNight, sundayMorning))
        #expect(!LockScreenPolicyResolver.policiesOverlap(saturdayNight, mondayMorning))
    }

    @Test func newlyIntroducedConflictsOnlyReportAddedRelationships() {
        let morning = LockScreenPolicy(
            name: "上午",
            powerCondition: .battery,
            startMinutes: 8 * 60,
            endMinutes: 12 * 60,
            idleMinutes: 10
        )
        let afternoon = LockScreenPolicy(
            name: "下午",
            powerCondition: .battery,
            startMinutes: 13 * 60,
            endMinutes: 18 * 60,
            idleMinutes: 10
        )
        var overlappingAfternoon = afternoon
        overlappingAfternoon.setStartMinutes(11 * 60)

        let introduced = LockScreenPolicyResolver.newlyConflictingPolicyIDs(
            for: overlappingAfternoon,
            replacing: afternoon,
            in: [morning, afternoon]
        )
        #expect(introduced == [morning.id])

        var stillOverlapping = overlappingAfternoon
        stillOverlapping.setStartMinutes(10 * 60)
        let existing = LockScreenPolicyResolver.newlyConflictingPolicyIDs(
            for: stillOverlapping,
            replacing: overlappingAfternoon,
            in: [morning, overlappingAfternoon]
        )
        #expect(existing.isEmpty)

        var connectedAfternoon = overlappingAfternoon
        connectedAfternoon.powerCondition = .connected
        let removed = LockScreenPolicyResolver.newlyConflictingPolicyIDs(
            for: connectedAfternoon,
            replacing: overlappingAfternoon,
            in: [morning, overlappingAfternoon]
        )
        #expect(removed.isEmpty)
    }

    @Test func screenshotPoliciesHaveDeterministicBoundariesAndPriority() {
        let night = LockScreenPolicy(
            name: "夜间",
            powerCondition: .any,
            startMinutes: 0,
            endMinutes: 7 * 60,
            idleMinutes: 5
        )
        let day = LockScreenPolicy(
            name: "白天",
            powerCondition: .battery,
            startMinutes: 7 * 60,
            endMinutes: 24 * 60,
            idleMinutes: 20
        )
        let strictDay = LockScreenPolicy(
            name: "时间段 1",
            powerCondition: .battery,
            startMinutes: 7 * 60,
            endMinutes: 24 * 60,
            idleMinutes: 5
        )
        let policies = [night, day, strictDay]

        let beforeBoundary = LockScreenPolicyResolver.resolve(
            policies: policies,
            at: date(2026, 7, 13, 6, 59),
            powerSource: .connected,
            calendar: calendar
        )
        let batteryDay = LockScreenPolicyResolver.resolve(
            policies: policies,
            at: date(2026, 7, 13, 7, 0),
            powerSource: .battery,
            calendar: calendar
        )
        let connectedDay = LockScreenPolicyResolver.resolve(
            policies: policies,
            at: date(2026, 7, 13, 7, 0),
            powerSource: .connected,
            calendar: calendar
        )
        let beforeMidnight = LockScreenPolicyResolver.resolve(
            policies: policies,
            at: date(2026, 7, 13, 23, 59),
            powerSource: .battery,
            calendar: calendar
        )
        let atMidnight = LockScreenPolicyResolver.resolve(
            policies: policies,
            at: date(2026, 7, 14, 0, 0),
            powerSource: .battery,
            calendar: calendar
        )

        #expect(beforeBoundary.selectedPolicy?.id == night.id)
        #expect(batteryDay.selectedPolicy?.id == strictDay.id)
        #expect(connectedDay.selectedPolicy == nil)
        #expect(beforeMidnight.selectedPolicy?.id == strictDay.id)
        #expect(atMidnight.selectedPolicy?.id == night.id)
    }

    @Test func overnightWeekdayPolicyUsesItsStartDay() {
        let policy = LockScreenPolicy(dayScope: .weekdays, startMinutes: 22 * 60, endMinutes: 6 * 60, idleMinutes: 5)

        // Tuesday 01:00 still belongs to the Monday overnight policy.
        #expect(policy.isActive(at: date(2026, 7, 14, 1, 0), calendar: calendar))
        // Monday 01:00 belongs to Sunday, which is not a weekday policy.
        #expect(!policy.isActive(at: date(2026, 7, 13, 1, 0), calendar: calendar))
    }

    @Test func policyRejectsEqualStartAndEndTimes() {
        let policy = LockScreenPolicy(startMinutes: 8 * 60, endMinutes: 8 * 60)

        #expect(!policy.hasValidTimeRange)
        #expect(!policy.isActive(at: date(2026, 7, 13, 8, 0), calendar: calendar))
    }

    @Test func policyAcceptsCustomIdleTime() {
        let policy = LockScreenPolicy(idleMinutes: 347)
        let cappedPolicy = LockScreenPolicy(idleMinutes: 9_999)

        #expect(policy.idleMinutes == 347)
        #expect(cappedPolicy.idleMinutes == 1_440)
    }

    @Test func directLockScheduleWaitsOnlyForRemainingIdleTime() {
        #expect(DirectLockSchedule.remainingDelay(idleSeconds: 120, threshold: 300) == 180.25)
        #expect(DirectLockSchedule.remainingDelay(idleSeconds: 299.8, threshold: 300) == 1)
    }

    @Test func disabledScreenSaverIsRepresentedAsZeroMinutes() {
        let baseline = ScreenSaverLockBaseline(idleTime: 0, askForPassword: true, askForPasswordDelay: 0)

        #expect(baseline.idleMinutes == 0)
        #expect(!baseline.isEmpty)
    }

    @Test func consoleEvidenceIsRequiredWhenLockFlagIsMissing() {
        var session: [String: Any] = ["kCGSSessionOnConsoleKey": true, "kCGSessionLoginDoneKey": true,
                                      "kCGSSessionUserIDKey": getuid()]
        #expect(SystemSessionState.resolve(session, displayAwake: true) == .unlocked)
        #expect(SystemSessionState.resolve(session, displayAwake: false) == .displayOff)
        #expect(SystemSessionState.resolve(nil, displayAwake: true) == .unknown)
        #expect(SystemSessionState.resolve([:], displayAwake: true) == .unknown)
        session["CGSSessionScreenIsLocked"] = "invalid"
        #expect(SystemSessionState.resolve(session, displayAwake: true) == .unknown)
        session["CGSSessionScreenIsLocked"] = false
        #expect(SystemSessionState.resolve(session, displayAwake: true) == .unlocked)
        session["kCGSSessionOnConsoleKey"] = false
        #expect(SystemSessionState.resolve(session, displayAwake: true) == .unknown)
        session["CGSSessionScreenIsLocked"] = NSNumber(value: 1)
        #expect(SystemSessionState.resolve(session, displayAwake: false) == .locked)
    }

    @Test func lockedBeforePreparationLeavesSystemUntouched() {
        let probe = LockAttemptProbe()
        probe.state = .locked
        let settings = activeSettings(suite: #function)
        let controller = probe.controller()
        controller.configure(settings: settings)
        #expect(controller.status == .locked)
        #expect(settings.lockScreenBaseline == nil)
        #expect(probe.fallbackIdleSeconds == nil)
        #expect(probe.assertionAcquisitions == 0)
    }

    @Test(arguments: [true, false]) func automaticFallbackRechecksInputAndDisplay(native: Bool) async {
        for input in [true, false] {
            let probe = LockAttemptProbe()
            let settings = activeSettings(suite: UUID().uuidString)
            let controller = probe.controller {
                if input { probe.idleSeconds = 0 } else { probe.state = .displayOff }
                return native
            }
            controller.configure(settings: settings)
            probe.idleSeconds = 120
            controller.handleIdleDeadline()
            await controller.lockAttemptTask?.value
            #expect(probe.nativeRequests == 1)
            #expect(probe.keyboardRequests == 0)
            #expect(controller.status != .locking)
            settings.setLockScreenPoliciesEnabled(false)
        }
    }

    @Test func explicitLockIgnoresIdleButRequiresAnAwakeConsoleForFallback() async {
        for state in [SystemSessionState.unknown, .displayOff, .locked, .unlocked] {
            let probe = LockAttemptProbe()
            let controller = probe.controller { probe.state = state; return false }
            controller.lockNow()
            await controller.lockAttemptTask?.value
            #expect(probe.nativeRequests == 1)
            #expect(probe.keyboardRequests == (state == .unlocked ? 1 : 0))
            #expect(controller.status == (state == .locked || state == .unlocked ? .locked : .lockFailed))
        }
    }

    @Test func shortcutChecksTheConsoleAfterNativeLock() async throws {
        for state in [SystemSessionState.displayOff, .unknown, .locked, .unlocked] {
            let probe = LockAttemptProbe()
            let intent = LockScreenNowIntent(
                requestNativeLock: { probe.nativeRequests += 1; probe.state = state; return false },
                requestKeyboardLock: { probe.keyboardRequests += 1; probe.state = .locked; return true },
                sessionState: { probe.state }
            )
            _ = try await intent.perform()
            #expect(probe.nativeRequests == 1)
            #expect(probe.keyboardRequests == (state == .unlocked ? 1 : 0))
        }
    }

    @Test func queuedMaintenanceCannotCrossSleepOrReactivation() throws {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: #function)
        let controller = probe.controller()
        controller.configure(settings: settings)
        let old = try #require(controller.environmentMaintenanceTimer)
        let releases = probe.assertionReleases
        controller.handleScreensDidSleep()
        #expect(probe.assertionReleases > releases)
        controller.handleMaintenance(old)
        controller.reevaluate()
        #expect(probe.assertionAcquisitions == 1)
        controller.handleScreensDidWake()
        let count = probe.assertionAcquisitions
        controller.handleMaintenance(old)
        #expect(probe.assertionAcquisitions == count)
        controller.handleSystemWillSleep()
        controller.handleScreensDidWake()
        #expect(probe.assertionAcquisitions == count)
    }

    @Test func maintenanceDoesNotApplyPendingEditsOrReassertWhileLocked() throws {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: #function)
        let controller = probe.controller()
        controller.configure(settings: settings)
        let old = try #require(controller.environmentMaintenanceTimer)
        settings.updateLockScreenPolicy(id: settings.lockScreenPolicies[0].id) { $0.idleMinutes = 3 }
        controller.handleMaintenance(old)
        #expect(probe.assertionAcquisitions == 1)
        #expect(probe.fallbackIdleSeconds == 120)
        controller.reevaluate()
        controller.handleMaintenance(old)
        #expect(probe.assertionAcquisitions == 2)
        #expect(probe.fallbackIdleSeconds == 240)
        let current = try #require(controller.environmentMaintenanceTimer)
        probe.state = .locked
        probe.screenSaverDisabled = false
        controller.handleMaintenance(current)
        #expect(!probe.screenSaverDisabled)
        #expect(probe.assertionAcquisitions == 2)
        #expect(controller.status == .locked)
    }

    @Test func systemWakeAloneCannotResumeSleepingDisplay() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: #function)
        let controller = probe.controller()
        controller.configure(settings: settings)
        controller.handleScreensDidSleep()
        controller.handleSystemWillSleep()
        controller.handleSystemDidWake()
        await controller.recoveryTask?.value
        controller.reconcileSessionState()
        #expect(probe.assertionAcquisitions == 1)
        probe.state = .unknown
        controller.handleScreensDidWake()
        #expect(probe.assertionAcquisitions == 1)
        probe.state = .unlocked
        controller.reconcileSessionState()
        #expect(probe.assertionAcquisitions == 2)
    }

    @Test func unchangedIdlePolicyCanStillUseKeyboardFallback() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: #function)
        let controller = probe.controller { true }
        controller.configure(settings: settings)
        probe.idleSeconds = 120
        controller.handleIdleDeadline()
        await controller.lockAttemptTask?.value
        #expect(probe.keyboardRequests == 1)
        #expect(controller.status == .locked)
    }

    @Test func togglingPoliciesDoesNotWakeTheDisplay() {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: #function)
        let controller = probe.controller()
        controller.configure(settings: settings)
        controller.handleScreensDidSleep()
        settings.setLockScreenPoliciesEnabled(false)
        settings.setLockScreenPoliciesEnabled(true)
        controller.reevaluate()
        #expect(probe.assertionAcquisitions == 1)
        #expect(probe.fallbackIdleSeconds == nil)
        controller.handleScreensDidWake()
        #expect(probe.assertionAcquisitions == 2)
    }

    @Test func queuedRestoreCannotOverwriteReenabledPolicy() throws {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: #function)
        let controller = probe.controller()
        controller.configure(settings: settings)
        probe.restoreSucceeds = false
        settings.setLockScreenPoliciesEnabled(false)
        let old = try #require(controller.baselineRestoreRetryTimer)
        probe.restoreSucceeds = true
        settings.setLockScreenPoliciesEnabled(true)
        controller.handleRestoreRetry(old)
        controller.reevaluate()
        controller.handleRestoreRetry(old)
        #expect(probe.restoreRequests == 1)
        #expect(settings.lockScreenBaseline == probe.baseline)
        #expect(probe.fallbackIdleSeconds == 120)
    }

    @Test func supersededWakeRecoveryCannotRestartNewPolicy() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: #function)
        let controller = probe.controller()
        controller.configure(settings: settings)
        controller.handleSystemWillSleep()
        controller.handleSystemDidWake()
        let recovery = controller.recoveryTask
        let replacement = activeSettings(suite: UUID().uuidString)
        controller.configure(settings: replacement)
        let count = probe.assertionAcquisitions
        await recovery?.value
        #expect(controller.activePolicy == replacement.lockScreenPolicies.first)
        #expect(probe.assertionAcquisitions == count)
    }

    @Test @MainActor func alreadyLockedSessionDoesNotSendAnotherRequest() async {
        let probe = LockAttemptProbe()
        let result = await LockScreenAttemptRunner.run(
            timing: testAttemptTiming,
            requestNativeLock: { probe.nativeRequests += 1; return false },
            requestKeyboardLock: { probe.keyboardRequests += 1; return false },
            sessionState: { .locked }
        )
        #expect(result == .locked)
        #expect(probe.nativeRequests == 0)
        #expect(probe.keyboardRequests == 0)
    }

    @Test @MainActor func nativeLockConfirmationSkipsKeyboardFallback() async {
        let probe = LockAttemptProbe()
        let result = await LockScreenAttemptRunner.run(
            timing: testAttemptTiming,
            requestNativeLock: {
                probe.nativeRequests += 1
                probe.isLocked = true
                return true
            },
            requestKeyboardLock: {
                probe.keyboardRequests += 1
                return true
            },
            sessionState: { probe.isLocked ? .locked : .unlocked }
        )

        #expect(result == .locked)
        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 0)
    }

    @Test @MainActor func manualLockUsesTheConfirmedDirectLockPath() async {
        let probe = LockAttemptProbe()
        let controller = LockScreenPolicyController(
            requestNativeLock: {
                probe.nativeRequests += 1
                probe.isLocked = true
                return true
            },
            requestKeyboardLock: {
                probe.keyboardRequests += 1
                return true
            },
            sessionState: { probe.isLocked ? .locked : .unlocked },
            attemptTiming: testAttemptTiming,
            environment: probe.environment
        )

        controller.lockNow()
        try? await Task.sleep(for: .milliseconds(30))

        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 0)
        #expect(controller.status == .locked)
    }

    @Test @MainActor func unconfirmedNativeLockUsesKeyboardFallback() async {
        let probe = LockAttemptProbe()
        let result = await LockScreenAttemptRunner.run(
            timing: testAttemptTiming,
            requestNativeLock: {
                probe.nativeRequests += 1
                return true
            },
            requestKeyboardLock: {
                probe.keyboardRequests += 1
                probe.isLocked = true
                return true
            },
            sessionState: { probe.isLocked ? .locked : .unlocked }
        )

        #expect(result == .locked)
        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 1)
    }

    @Test @MainActor func unavailableLockMethodsFailWithoutFalseConfirmation() async {
        let probe = LockAttemptProbe()
        let result = await LockScreenAttemptRunner.run(
            timing: testAttemptTiming,
            requestNativeLock: {
                probe.nativeRequests += 1
                return false
            },
            requestKeyboardLock: {
                probe.keyboardRequests += 1
                return false
            },
            sessionState: { probe.isLocked ? .locked : .unlocked }
        )

        #expect(result == .failed)
        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 1)
    }

    @Test @MainActor func cancelledLockAttemptDoesNotSendAnyLockRequest() async {
        let probe = LockAttemptProbe()
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await LockScreenAttemptRunner.run(
                timing: .standard,
                requestNativeLock: { probe.nativeRequests += 1; return false },
                requestKeyboardLock: { probe.keyboardRequests += 1; return true },
                sessionState: { .unlocked }
            )
        }
        #expect(await task.value == .cancelled)
        #expect(probe.nativeRequests == 0)
        #expect(probe.keyboardRequests == 0)
    }

    @Test @MainActor func cancellingLockAttemptPreventsDelayedKeyboardFallback() async {
        let probe = LockAttemptProbe()
        let nativeRequest = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            await LockScreenAttemptRunner.run(
                timing: LockScreenAttemptTiming(
                    pollInterval: .seconds(30),
                    maximumPollCount: 10,
                    keyboardFallbackPoll: 5,
                    retryDelay: 1
                ),
                requestNativeLock: {
                    probe.nativeRequests += 1
                    nativeRequest.continuation.yield(())
                    nativeRequest.continuation.finish()
                    return true
                },
                requestKeyboardLock: {
                    probe.keyboardRequests += 1
                    return true
                },
                sessionState: { probe.isLocked ? .locked : .unlocked }
            )
        }

        var requests = nativeRequest.stream.makeAsyncIterator()
        _ = await requests.next()
        task.cancel()
        let result = await task.value

        #expect(result == .cancelled)
        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 0)
    }

    @Test @MainActor func disablingPolicyImmediatelyCancelsPendingFallback() async {
        let probe = LockAttemptProbe()
        probe.idleSeconds = 120
        let settings = activeSettings(suite: "LockScreenPolicyTests.disablingPolicyImmediatelyCancelsPendingFallback")
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: {
                probe.nativeRequests += 1
                return true
            },
            requestKeyboardLock: {
                probe.keyboardRequests += 1
                return true
            },
            sessionState: { probe.isLocked ? .locked : .unlocked },
            attemptTiming: LockScreenAttemptTiming(
                pollInterval: .milliseconds(20),
                maximumPollCount: 20,
                keyboardFallbackPoll: 5,
                retryDelay: 1
            ),
            environment: probe.environment
        )

        controller.configure(settings: settings)
        try? await Task.sleep(for: .milliseconds(30))
        settings.setLockScreenPoliciesEnabled(false)
        try? await Task.sleep(for: .milliseconds(150))

        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 0)
        #expect(controller.status == .disabled)
    }

    @Test @MainActor func wakeAndSessionActivationShareOneDelayedRecovery() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: "LockScreenPolicyTests.wakeAndSessionActivationShareOneDelayedRecovery")
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: {
                probe.nativeRequests += 1
                probe.isLocked = true
                return true
            },
            requestKeyboardLock: { false },
            sessionState: { probe.isLocked ? .locked : .unlocked },
            attemptTiming: testAttemptTiming,
            recoveryDelay: .milliseconds(30),
            environment: probe.environment
        )

        controller.configure(settings: settings)
        controller.handleSystemWillSleep()
        probe.idleSeconds = 120
        controller.handleSessionDidBecomeActive()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(probe.nativeRequests == 0)

        controller.handleSystemDidWake()
        try? await Task.sleep(for: .milliseconds(10))
        #expect(probe.nativeRequests == 0)
        // Wait for the async confirmation rather than assuming the full test
        // suite will schedule it inside one fixed wall-clock delay.
        for _ in 0..<40 where probe.nativeRequests == 0 {
            try? await Task.sleep(for: .milliseconds(25))
        }

        #expect(probe.nativeRequests == 1)
        #expect(controller.status == .locked)
    }

    @Test @MainActor func everyLoginResumesPolicyAndAllowsTheNextLock() async {
        let probe = LockAttemptProbe()
        probe.idleSeconds = 120
        let settings = activeSettings(suite: "LockScreenPolicyTests.everyLoginResumesPolicyAndAllowsTheNextLock")
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: {
                probe.nativeRequests += 1
                probe.isLocked = true
                return true
            },
            requestKeyboardLock: { false },
            sessionState: { probe.isLocked ? .locked : .unlocked },
            attemptTiming: testAttemptTiming,
            environment: probe.environment
        )

        controller.configure(settings: settings)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.status == .locked)
        #expect(probe.nativeRequests == 1)

        probe.isLocked = false
        probe.idleSeconds = 0
        controller.handleSessionDidBecomeActive()
        #expect(controller.status == .active(timeRange: "00:00 - 40:00", idleMinutes: 1))

        probe.idleSeconds = 120
        controller.reevaluate()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.status == .locked)
        #expect(probe.nativeRequests == 2)
    }

    @Test @MainActor func watchdogRecoversWhenUnlockNotificationIsMissed() async {
        let probe = LockAttemptProbe()
        probe.idleSeconds = 120
        let settings = activeSettings(suite: "LockScreenPolicyTests.watchdogRecoversWhenUnlockNotificationIsMissed")
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: {
                probe.nativeRequests += 1
                probe.isLocked = true
                return true
            },
            requestKeyboardLock: { false },
            sessionState: { probe.isLocked ? .locked : .unlocked },
            attemptTiming: testAttemptTiming,
            environment: probe.environment
        )

        controller.configure(settings: settings)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(controller.status == .locked)

        probe.isLocked = false
        probe.idleSeconds = 0
        controller.reconcileSessionState()

        #expect(controller.status == .active(timeRange: "00:00 - 40:00", idleMinutes: 1))
        #expect(probe.assertionAcquisitions >= 2)
    }

    @Test @MainActor func environmentFailureIsVisibleAndTerminationRestoresBaseline() {
        let probe = LockAttemptProbe()
        probe.screenSaverWriteSucceeds = false
        probe.assertionSucceeds = false
        let settings = activeSettings(suite: "LockScreenPolicyTests.environmentFailureIsVisibleAndTerminationRestoresBaseline")
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            environment: probe.environment
        )

        controller.configure(settings: settings)
        #expect(controller.status.isEnvironmentFailure)

        controller.prepareForTermination()
        #expect(probe.restoreRequests == 1)
        #expect(probe.assertionReleases > 0)
    }

    @Test @MainActor func emptySystemBaselineSurvivesReevaluationAndRestoresExactly() {
        let probe = LockAttemptProbe()
        probe.baseline = ScreenSaverLockBaseline(
            idleTime: nil,
            askForPassword: nil,
            askForPasswordDelay: nil
        )
        let settings = activeSettings(suite: "LockScreenPolicyTests.emptySystemBaselineSurvivesReevaluationAndRestoresExactly")
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            environment: probe.environment
        )

        controller.configure(settings: settings)
        #expect(settings.lockScreenBaseline == probe.baseline)
        #expect(probe.screenSaverDisabled)
        #expect(probe.fallbackIdleSeconds == 120)

        controller.reevaluate()
        #expect(settings.lockScreenBaseline == probe.baseline)

        settings.setLockScreenPoliciesEnabled(false)
        #expect(probe.restoredBaseline == probe.baseline)
        #expect(!probe.screenSaverDisabled)
        #expect(settings.lockScreenBaseline == nil)
    }

    @Test func lockScreenStatusReflectsCurrentPhase() {
        #expect(LockScreenPolicyStatus.disabled.text == "已关闭")
        #expect(
            LockScreenPolicyStatus.active(timeRange: "00:00 - 07:00", idleMinutes: 5).text
                == "正在执行：00:00 - 07:00，闲置 5 分钟后直接锁定"
        )
        #expect(LockScreenPolicyStatus.locking.text == "已达到闲置时间，正在直接锁定")
        #expect(LockScreenPolicyStatus.lockFailed.text == "系统未响应锁定请求，将自动重试")
        #expect(LockScreenPolicyStatus.waitingForPower(.connected).text == "等待接通电源")
    }

    @Test @MainActor func controllerReevaluatesPolicyAgainstPowerSource() {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: "LockScreenPolicyTests.controllerReevaluatesPolicyAgainstPowerSource")
        let id = settings.lockScreenPolicies[0].id
        settings.updateLockScreenPolicy(id: id) { $0.powerCondition = .connected }
        probe.powerSourceState = .battery
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            powerSourceProvider: { probe.powerSourceState },
            environment: probe.environment
        )

        controller.configure(settings: settings)
        #expect(controller.activePolicy == nil)
        #expect(controller.status == .waitingForPower(.connected))

        probe.powerSourceState = .connected
        controller.reevaluate()
        #expect(controller.activePolicy?.id == id)
    }

    @Test @MainActor func unknownPowerSourceHasAnExplicitWaitingState() {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: "LockScreenPolicyTests.unknownPowerSourceHasAnExplicitWaitingState")
        let id = settings.lockScreenPolicies[0].id
        settings.updateLockScreenPolicy(id: id) { $0.powerCondition = .battery }
        probe.powerSourceState = .unknown
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            powerSourceProvider: { probe.powerSourceState },
            environment: probe.environment
        )

        controller.configure(settings: settings)

        #expect(controller.activePolicy == nil)
        #expect(controller.status == .waitingForPowerSource)
    }

    @Test @MainActor func sleepPausesEveryReevaluationUntilWakeRecovery() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(suite: "LockScreenPolicyTests.sleepPausesEveryReevaluationUntilWakeRecovery")
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: {
                probe.nativeRequests += 1
                return true
            },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            powerSourceProvider: { probe.powerSourceState },
            recoveryDelay: .milliseconds(30),
            environment: probe.environment
        )

        controller.configure(settings: settings)
        let acquisitionsBeforeSleep = probe.assertionAcquisitions
        controller.handleSystemWillSleep()
        probe.idleSeconds = 120
        controller.reevaluate()
        settings.updateLockScreenPolicy(id: settings.lockScreenPolicies[0].id) {
            $0.idleMinutes = 2
        }
        try? await Task.sleep(for: .milliseconds(150))

        #expect(probe.assertionAcquisitions == acquisitionsBeforeSleep)
        #expect(probe.nativeRequests == 0)

        controller.handleSystemDidWake()
        for _ in 0..<100 {
            if probe.assertionAcquisitions > acquisitionsBeforeSleep && probe.nativeRequests == 1 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(probe.assertionAcquisitions > acquisitionsBeforeSleep)
        #expect(probe.nativeRequests == 1)
    }

    @Test @MainActor func waitingPeriodClearsBaselineAndRecapturesExternalChanges() {
        let probe = LockAttemptProbe()
        let settings = activeSettings(
            suite: "LockScreenPolicyTests.waitingPeriodClearsBaselineAndRecapturesExternalChanges"
        )
        let id = settings.lockScreenPolicies[0].id
        settings.updateLockScreenPolicy(id: id) { $0.powerCondition = .connected }
        probe.powerSourceState = .connected
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            powerSourceProvider: { probe.powerSourceState },
            environment: probe.environment
        )

        controller.configure(settings: settings)
        #expect(settings.lockScreenBaseline == probe.baseline)

        probe.powerSourceState = .battery
        controller.reevaluate()
        #expect(settings.lockScreenBaseline == nil)

        let externallyChangedBaseline = ScreenSaverLockBaseline(
            idleTime: 1_200,
            askForPassword: true,
            askForPasswordDelay: 30
        )
        probe.baseline = externallyChangedBaseline
        probe.powerSourceState = .connected
        controller.reevaluate()
        #expect(settings.lockScreenBaseline == externallyChangedBaseline)

        settings.setLockScreenPoliciesEnabled(false)
        #expect(probe.restoredBaseline == externallyChangedBaseline)
    }

    @Test @MainActor func failedBaselineRestoreRetriesWithoutNormalPolling() async {
        let probe = LockAttemptProbe()
        let settings = activeSettings(
            suite: "LockScreenPolicyTests.failedBaselineRestoreRetriesWithoutNormalPolling"
        )
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            baselineRestoreRetryInterval: 0.02,
            environment: probe.environment
        )

        controller.configure(settings: settings)
        probe.restoreSucceeds = false
        settings.setLockScreenPoliciesEnabled(false)
        #expect(controller.status.isEnvironmentFailure)
        #expect(settings.lockScreenBaseline != nil)

        probe.restoreSucceeds = true
        let deadline = ContinuousClock.now + .seconds(1)
        while controller.status != .disabled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(controller.status == .disabled)
        #expect(settings.lockScreenBaseline == nil)
        #expect(probe.restoreRequests >= 2)
    }

    @Test @MainActor func inactiveUnlockedSessionIsPausedInsteadOfReportedAsLocked() {
        let probe = LockAttemptProbe()
        let settings = activeSettings(
            suite: "LockScreenPolicyTests.inactiveUnlockedSessionIsPausedInsteadOfReportedAsLocked"
        )
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { 0 },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { probe.isLocked ? .locked : .unlocked },
            environment: probe.environment
        )

        controller.configure(settings: settings)
        probe.isLocked = false
        controller.handleSessionDidResignActive()
        #expect(controller.status == .sessionInactive)
        let acquisitionsWhileInactive = probe.assertionAcquisitions
        controller.reevaluate()
        #expect(controller.status == .sessionInactive)
        #expect(probe.assertionAcquisitions == acquisitionsWhileInactive)

        probe.isLocked = true
        controller.handleScreenDidLock()
        #expect(controller.status == .locked)
    }

    @Test @MainActor func powerChangeCancelsAnObsoleteLockAttempt() async {
        let probe = LockAttemptProbe()
        probe.idleSeconds = 120
        probe.powerSourceState = .connected
        let suite = "LockScreenPolicyTests.powerChangeCancelsAnObsoleteLockAttempt"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        let connectedID = settings.lockScreenPolicies[0].id
        settings.updateLockScreenPolicy(id: connectedID) {
            $0.startMinutes = 0
            $0.endMinutes = 40 * 60
            $0.idleMinutes = 1
            $0.powerCondition = .connected
        }
        settings.addLockScreenPolicy()
        let batteryID = settings.lockScreenPolicies[1].id
        settings.updateLockScreenPolicy(id: batteryID) {
            $0.startMinutes = 0
            $0.endMinutes = 40 * 60
            $0.idleMinutes = 20
            $0.powerCondition = .battery
        }
        settings.setLockScreenPoliciesEnabled(true)
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: {
                probe.nativeRequests += 1
                return true
            },
            requestKeyboardLock: {
                probe.keyboardRequests += 1
                return true
            },
            sessionState: { .unlocked },
            powerSourceProvider: { probe.powerSourceState },
            attemptTiming: LockScreenAttemptTiming(
                pollInterval: .milliseconds(10),
                maximumPollCount: 20,
                keyboardFallbackPoll: 2,
                retryDelay: 1
            ),
            environment: probe.environment
        )

        controller.configure(settings: settings)
        try? await Task.sleep(for: .milliseconds(5))
        probe.powerSourceState = .battery
        controller.reevaluate()
        try? await Task.sleep(for: .milliseconds(50))

        #expect(probe.nativeRequests == 1)
        #expect(probe.keyboardRequests == 0)
        #expect(controller.activePolicy?.id == batteryID)
        #expect(controller.status == .active(timeRange: "00:00 - 40:00", idleMinutes: 20))
    }

    @Test func customWeekdaysMatchOnlySelectedDays() {
        let policy = LockScreenPolicy(
            dayScope: .custom,
            customWeekdays: [2, 4, 6],
            startMinutes: 9 * 60,
            endMinutes: 18 * 60
        )

        #expect(policy.isActive(at: date(2026, 7, 13, 12, 0), calendar: calendar)) // Monday
        #expect(!policy.isActive(at: date(2026, 7, 14, 12, 0), calendar: calendar)) // Tuesday
        #expect(policy.isActive(at: date(2026, 7, 15, 12, 0), calendar: calendar)) // Wednesday
    }

    @Test func customTimeParserSupportsExtendedEndTimes() {
        #expect(LockScreenPolicy.minutes(from: "00:00") == 0)
        #expect(LockScreenPolicy.minutes(from: "24:00") == nil)
        #expect(LockScreenPolicy.minutes(from: "24:00", maximumHour: 40) == 1_440)
        #expect(LockScreenPolicy.minutes(from: "25:00", maximumHour: 40) == 1_500)
        #expect(LockScreenPolicy.minutes(from: "39:59", maximumHour: 40) == 2_399)
        #expect(LockScreenPolicy.minutes(from: "40:00", maximumHour: 40) == 2_400)
        #expect(LockScreenPolicy.minutes(from: "20:37") == 1_237)
        #expect(LockScreenPolicy.minutes(from: "23:59") == 1_439)
        #expect(LockScreenPolicy.minutes(from: "40:01", maximumHour: 40) == nil)
        #expect(LockScreenPolicy.minutes(from: "08:60") == nil)
        #expect(LockScreenPolicy.minutes(from: "8pm") == nil)
    }

    @Test func extendedEndTimeMapsToTheFollowingDay() {
        let policy = LockScreenPolicy(startMinutes: 20 * 60, endMinutes: 25 * 60, idleMinutes: 20)

        #expect(policy.timeRangeText == "20:00 - 25:00")
        #expect(policy.isActive(at: date(2026, 7, 13, 23, 0), calendar: calendar))
        #expect(policy.isActive(at: date(2026, 7, 14, 0, 59), calendar: calendar))
        #expect(!policy.isActive(at: date(2026, 7, 14, 1, 0), calendar: calendar))
    }

    @Test func extendedPolicyKeepsItsStartDayScope() {
        let policy = LockScreenPolicy(
            dayScope: .custom,
            customWeekdays: [2],
            startMinutes: 0,
            endMinutes: 40 * 60,
            idleMinutes: 20
        )

        #expect(policy.isActive(at: date(2026, 7, 13, 0, 0), calendar: calendar))
        #expect(policy.isActive(at: date(2026, 7, 14, 15, 59), calendar: calendar))
        #expect(!policy.isActive(at: date(2026, 7, 14, 16, 0), calendar: calendar))
    }

    @Test func overnightNormalizationNeverExceedsFortyHours() {
        let policy = LockScreenPolicy(startMinutes: 23 * 60, endMinutes: 18 * 60)

        #expect(policy.endMinutes == 40 * 60)
        #expect(policy.timeRangeText == "23:00 - 40:00")
    }

    @Test func endOfDayTimeKeepsSameDayScheduleActiveUntilMidnight() {
        let policy = LockScreenPolicy(startMinutes: 12 * 60, endMinutes: 24 * 60, idleMinutes: 5)

        #expect(policy.timeRangeText == "12:00 - 24:00")
        #expect(policy.isActive(at: date(2026, 7, 13, 23, 59), calendar: calendar))
        #expect(!policy.isActive(at: date(2026, 7, 14, 0, 0), calendar: calendar))
    }

    @Test func endOfDayUsesLocalMidnightAcrossDaylightSavingTime() {
        var newYorkCalendar = Calendar(identifier: .gregorian)
        newYorkCalendar.timeZone = TimeZone(identifier: "America/New_York")!
        let policy = LockScreenPolicy(
            dayScope: .custom,
            customWeekdays: [1],
            startMinutes: 0,
            endMinutes: 24 * 60,
            idleMinutes: 5
        )

        #expect(policy.isActive(
            at: date(2026, 3, 8, 23, 59, calendar: newYorkCalendar),
            calendar: newYorkCalendar
        ))
        #expect(!policy.isActive(
            at: date(2026, 3, 9, 0, 0, calendar: newYorkCalendar),
            calendar: newYorkCalendar
        ))
    }

    @Test @MainActor func legacyPolicyDataDecodesWithoutCustomWeekdays() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","isEnabled":true,"dayScope":"weekdays","startMinutes":720,"endMinutes":1440,"idleMinutes":15}
        """

        let policy = try JSONDecoder().decode(LockScreenPolicy.self, from: Data(json.utf8))
        #expect(policy.name.isEmpty)
        #expect(policy.customWeekdays == Set(2...6))
        #expect(policy.powerCondition == .any)
        #expect(policy.endMinutes == 1_440)
    }

    @Test @MainActor func legacyOvernightPolicyMigratesToExtendedTime() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","isEnabled":true,"dayScope":"everyDay","startMinutes":1320,"endMinutes":360,"idleMinutes":20}
        """

        let policy = try JSONDecoder().decode(LockScreenPolicy.self, from: Data(json.utf8))
        #expect(policy.endMinutes == 30 * 60)
        #expect(policy.timeRangeText == "22:00 - 30:00")
    }

    @Test func settingsPersistLockScreenPolicies() {
        let suite = "LockScreenPolicyTests.settingsPersistLockScreenPolicies"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)

        #expect(!settings.lockScreenPoliciesEnabled)
        settings.addLockScreenPolicy()
        let id = settings.lockScreenPolicies[0].id
        settings.updateLockScreenPolicy(id: id) {
            $0.name = "深夜专注"
            $0.powerCondition = .connected
        }
        settings.lockScreenPoliciesEnabled = true

        let loaded = MonitorSettings(defaults: defaults)
        #expect(loaded.lockScreenPoliciesEnabled)
        #expect(loaded.lockScreenPolicies.count == 1)
        #expect(loaded.lockScreenPolicies.first?.name == "深夜专注")
        #expect(loaded.lockScreenPolicies.first?.powerCondition == .connected)
        #expect(loaded.lockScreenPolicies.first?.idleMinutes == 10)
    }

    @Test func masterLockScreenSwitchPreservesMutedRules() {
        let suite = "LockScreenPolicyTests.masterLockScreenSwitchPreservesMutedRules"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()

        var disabledPolicy = settings.lockScreenPolicies[0]
        disabledPolicy.isEnabled = false
        settings.updateLockScreenPolicy(disabledPolicy)
        settings.setLockScreenPoliciesEnabled(true)

        #expect(settings.lockScreenPoliciesEnabled)
        #expect(settings.lockScreenPolicies.allSatisfy { !$0.isEnabled })

        let loaded = MonitorSettings(defaults: defaults)
        #expect(loaded.lockScreenPoliciesEnabled)
        #expect(loaded.lockScreenPolicies.allSatisfy { !$0.isEnabled })
    }

    @Test func mutedRuleDoesNotResolveOrScheduleTransitions() throws {
        let policy = LockScreenPolicy(
            isEnabled: false,
            startMinutes: 0,
            endMinutes: 24 * 60,
            idleMinutes: 5
        )
        let now = try #require(Calendar.current.date(
            from: DateComponents(year: 2026, month: 8, day: 9, hour: 12)
        ))

        let resolution = LockScreenPolicyResolver.resolve(
            policies: [policy],
            at: now,
            powerSource: .connected
        )

        #expect(resolution.selectedPolicy == nil)
        #expect(resolution.timeActivePolicies.isEmpty)
        #expect(policy.transitionDates(after: now).isEmpty)
    }

    @Test @MainActor func allMutedRulesKeepTheLockEnvironmentInactive() {
        let suite = "LockScreenPolicyTests.allMutedRulesKeepTheLockEnvironmentInactive"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        settings.updateLockScreenPolicy(id: settings.lockScreenPolicies[0].id) {
            $0.isEnabled = false
        }
        settings.setLockScreenPoliciesEnabled(true)
        let probe = LockAttemptProbe()
        let controller = LockScreenPolicyController(
            idleSecondsProvider: { probe.idleSeconds },
            requestNativeLock: { false },
            requestKeyboardLock: { false },
            sessionState: { .unlocked },
            powerSourceProvider: { .connected },
            environment: probe.environment
        )

        controller.configure(settings: settings)

        #expect(controller.status == .noRules)
        #expect(!probe.screenSaverDisabled)
        #expect(probe.assertionAcquisitions == 0)
    }

    @Test func legacyRuleWithoutEnabledFieldDefaultsToEnabled() throws {
        let id = UUID()
        let json = """
        {"id":"\(id.uuidString)","dayScope":"everyDay","startMinutes":540,"endMinutes":1080,"idleMinutes":10}
        """

        let policy = try JSONDecoder().decode(LockScreenPolicy.self, from: Data(json.utf8))
        #expect(policy.isEnabled)
    }

    @Test func fieldUpdatesAlwaysMutateTheLatestStoredPolicy() {
        let suite = "LockScreenPolicyTests.fieldUpdatesAlwaysMutateTheLatestStoredPolicy"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        let id = settings.lockScreenPolicies[0].id

        settings.updateLockScreenPolicy(id: id) { $0.startMinutes = 20 * 60 }
        settings.updateLockScreenPolicy(id: id) { $0.endMinutes = 24 * 60 }
        settings.updateLockScreenPolicy(id: id) { $0.idleMinutes = 37 }
        settings.updateLockScreenPolicy(id: id) { $0.name = "工作时间" }

        let policy = settings.lockScreenPolicies[0]
        #expect(policy.startMinutes == 20 * 60)
        #expect(policy.endMinutes == 24 * 60)
        #expect(policy.idleMinutes == 37)
        #expect(policy.name == "工作时间")
    }

    @Test func overnightInputIsNormalizedBeforePersistence() {
        let suite = "LockScreenPolicyTests.overnightInputIsNormalizedBeforePersistence"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        let id = settings.lockScreenPolicies[0].id

        settings.updateLockScreenPolicy(id: id) {
            $0.setStartMinutes(22 * 60)
            $0.setEndMinutes(6 * 60)
        }

        #expect(settings.lockScreenPolicies[0].endMinutes == 30 * 60)
        #expect(settings.lockScreenPolicies[0].timeRangeText == "22:00 - 30:00")
        let loaded = MonitorSettings(defaults: defaults)
        #expect(loaded.lockScreenPolicies[0].endMinutes == 30 * 60)
        #expect(loaded.lockScreenPolicies[0].timeRangeText == "22:00 - 30:00")
    }

    @Test func addedPolicyContinuesThroughEndOfDay() {
        let suite = "LockScreenPolicyTests.addedPolicyContinuesThroughEndOfDay"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        let firstID = settings.lockScreenPolicies[0].id
        settings.updateLockScreenPolicy(id: firstID) {
            $0.startMinutes = 0
            $0.endMinutes = 7 * 60
        }

        settings.addLockScreenPolicy()

        #expect(settings.lockScreenPolicies[1].startMinutes == 7 * 60)
        #expect(settings.lockScreenPolicies[1].endMinutes == 24 * 60)
    }

    @Test func addedPolicyUsesTheFirstAvailableDefaultName() {
        let suite = "LockScreenPolicyTests.addedPolicyUsesTheFirstAvailableDefaultName"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        settings.addLockScreenPolicy()
        settings.addLockScreenPolicy()

        settings.removeLockScreenPolicy(id: settings.lockScreenPolicies[1].id)
        settings.addLockScreenPolicy()

        #expect(settings.lockScreenPolicies.map(\.name) == ["时间段 1", "时间段 3", "时间段 2"])
    }

    @Test func addedPolicyReservesFallbackNamesFromLegacyRules() throws {
        let suite = "LockScreenPolicyTests.addedPolicyReservesFallbackNamesFromLegacyRules"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let firstID = UUID()
        let secondID = UUID()
        let legacyJSON = """
        [
          {"id":"\(firstID.uuidString)","isEnabled":true,"dayScope":"everyDay","startMinutes":0,"endMinutes":420,"idleMinutes":5},
          {"id":"\(secondID.uuidString)","isEnabled":true,"dayScope":"everyDay","startMinutes":420,"endMinutes":1440,"idleMinutes":20}
        ]
        """
        defaults.set(Data(legacyJSON.utf8), forKey: "settings.lockScreen.policies")
        let settings = MonitorSettings(defaults: defaults)

        settings.addLockScreenPolicy()

        #expect(settings.lockScreenPolicies.map(\.name) == ["", "", "时间段 3"])
    }

    @Test func policyNameIsNormalizedAtTheSettingsBoundary() {
        let suite = "LockScreenPolicyTests.policyNameIsNormalizedAtTheSettingsBoundary"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        let id = settings.lockScreenPolicies[0].id

        settings.updateLockScreenPolicy(id: id) {
            $0.name = "  这是一个超过十六个字符的自定义锁屏时间段名称  "
        }

        #expect(settings.lockScreenPolicies[0].name == "这是一个超过十六个字符的自定义锁")
        #expect(settings.lockScreenPolicies[0].name.count == LockScreenPolicy.maximumNameLength)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        date(year, month, day, hour, minute, calendar: calendar)
    }

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int,
        calendar: Calendar
    ) -> Date {
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return calendar.date(from: components)!
    }

    private var testAttemptTiming: LockScreenAttemptTiming {
        LockScreenAttemptTiming(
            pollInterval: .milliseconds(1),
            maximumPollCount: 4,
            keyboardFallbackPoll: 1,
            retryDelay: 1
        )
    }

    @MainActor
    private func activeSettings(suite: String) -> MonitorSettings {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        settings.addLockScreenPolicy()
        let id = settings.lockScreenPolicies[0].id
        settings.updateLockScreenPolicy(id: id) {
            $0.startMinutes = 0
            $0.endMinutes = 40 * 60
            $0.idleMinutes = 1
        }
        settings.setLockScreenPoliciesEnabled(true)
        return settings
    }
}
