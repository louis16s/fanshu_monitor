import AppIntents
import Foundation

struct GetPowerFlowIntent: AppIntent {
    static let title: LocalizedStringResource = "shortcut.power-flow.title"
    static let description = IntentDescription("shortcut.power-flow.description")
    static let openAppWhenRun = false
    private static let telemetryQueue = DispatchQueue(
        label: "com.fanshu.monitor.shortcut-telemetry",
        qos: .userInitiated
    )

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        try Task.checkCancellation()
        let telemetry = await withCheckedContinuation { continuation in
            Self.telemetryQueue.async {
                continuation.resume(returning: BatteryPowerTelemetryReader.readCurrent())
            }
        }
        try Task.checkCancellation()
        guard let telemetry else {
            let message = String(localized: "shortcut.power-flow.unavailable")
            return .result(value: message, dialog: IntentDialog(stringLiteral: message))
        }

        let input = wattStringAllowZero(telemetry.adapterInputWatts)
        let system = wattString(telemetry.resolvedSystemLoadWatts)
        let battery = BatteryPowerTelemetry.batteryFlowText(telemetry.batteryWatts)
        let message = String(
            format: String(localized: "shortcut.power-flow.result"),
            input,
            system,
            battery
        )
        return .result(value: message, dialog: IntentDialog(stringLiteral: message))
    }
}

struct LockScreenNowIntent: AppIntent {
    static let title: LocalizedStringResource = "shortcut.lock-screen.title"
    static let description = IntentDescription("shortcut.lock-screen.description")
    static let openAppWhenRun = false

    var requestNativeLock: @MainActor @Sendable () -> Bool = { DirectScreenLocker.requestNativeLock() }
    var requestKeyboardLock: @MainActor @Sendable () -> Bool = { DirectScreenLocker.requestKeyboardLock() }
    var sessionState: @MainActor @Sendable () -> SystemSessionState = { SystemSessionState.current() }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = await LockScreenAttemptRunner.run(
            timing: .standard,
            requestNativeLock: requestNativeLock,
            requestKeyboardLock: requestKeyboardLock,
            sessionState: sessionState
        )
        let key = result == .locked
            ? "shortcut.lock-screen.success"
            : "shortcut.lock-screen.failed"
        return .result(dialog: IntentDialog(stringLiteral: String(localized: String.LocalizationValue(key))))
    }
}

struct FanshuMonitorShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: GetPowerFlowIntent(),
            phrases: [
                "用 \(.applicationName) 查看功率分流",
                "Get power flow with \(.applicationName)"
            ],
            shortTitle: "shortcut.power-flow.short-title",
            systemImageName: "bolt.horizontal.circle"
        )
        AppShortcut(
            intent: LockScreenNowIntent(),
            phrases: [
                "用 \(.applicationName) 立即锁屏",
                "Lock my Mac with \(.applicationName)"
            ],
            shortTitle: "shortcut.lock-screen.short-title",
            systemImageName: "lock.fill"
        )
    }
}
