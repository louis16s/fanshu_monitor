import Foundation

nonisolated enum MonitorConstants {
    // MARK: Severity Thresholds
    static let criticalThreshold = 88.0
    static let warningThreshold = 72.0
    static let batteryCriticalThreshold = 12.0
    static let batteryWarningThreshold = 25.0

    // MARK: Animation
    static let animationInterval = 5.0
    static let menuBarLoadChangeThreshold = 5.0
    static let menuBarLoadSmoothStep = 100.0

    // MARK: Panel Dimensions
    static let panelWidth = 320.0
    static let rowCornerRadius = 8.0

    // MARK: Animation Durations
    static let cpuAnimationDuration = 0.30
    static let batteryAnimationDuration = 2.80
    static let gpuAnimationDuration = 0.85
    static let defaultAnimationDuration = 1.65

    // MARK: Sampling
    static let maxSamples = 28
    static let sparklineMaxPoints = 24
}

nonisolated enum AppRuntime {
    static let isRunningTests =
        ProcessInfo.processInfo.environment["FANSHU_TEST_MODE"] == "1"
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
}
