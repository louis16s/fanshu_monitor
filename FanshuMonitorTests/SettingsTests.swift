//
//  SettingsTests.swift
//  FanshuMonitorTests
//

import Foundation
import Testing
@testable import FanshuMonitor

@MainActor
struct SettingsTests {
    @Test func settingsWindowResizeUsesDistanceFromTargetSize() {
        let target = SettingsWindowMetrics.contentSize
        #expect(!SettingsWindowMetrics.needsResize(currentSize: target, targetSize: target))
        #expect(!SettingsWindowMetrics.needsResize(
            currentSize: NSSize(width: target.width + 0.4, height: target.height),
            targetSize: target
        ))
        #expect(SettingsWindowMetrics.needsResize(
            currentSize: NSSize(width: target.width + 1, height: target.height),
            targetSize: target
        ))
    }

    @Test func monitorModulesUseOneLogicalSettingsOrder() {
        #expect(MonitorKind.settingsOrder == [
            .cpu,
            .gpu,
            .memory,
            .battery,
            .codex,
        ])
        #expect(Set(MonitorKind.settingsOrder) == Set(MonitorKind.allCases))
    }

    @Test func codexOptionsGroupQuotasBeforeTasksAndExtras() {
        #expect(MonitorKind.codex.availableMetrics.map(\.id) == [
            "plan",
            "five-hour",
            "five-hour-reset",
            "weekly",
            "weekly-reset",
            "active-tasks",
            "reset-credits",
        ])
    }

    @Test func independentlyConfiguredMetricsStayOutOfThePrimaryGroup() {
        #expect(!MonitorKind.battery.primarySettingsMetrics.contains { $0.id == "power-flow" })
        #expect(!MonitorKind.codex.primarySettingsMetrics.contains { $0.id == "active-tasks" })
        #expect(MonitorKind.battery.availableMetrics.contains { $0.id == "power-flow" })
    }

    @Test func gpuMetricsDoNotExposeTemperature() {
        let metrics = MonitorKind.gpu.availableMetrics
        #expect(metrics.map(\.id) == ["gpu-memory", "allocated", "render", "tiler"])
    }

    @Test func lockScreenPolicyOrderPersistsAfterMovingACard() {
        let suite = "lockScreenPolicyOrderPersistsAfterMovingACard"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)

        settings.addLockScreenPolicy()
        settings.addLockScreenPolicy()
        settings.addLockScreenPolicy()
        let originalIDs = settings.lockScreenPolicies.map(\.id)

        settings.moveLockScreenPolicy(id: originalIDs[0], to: originalIDs[2])

        #expect(settings.lockScreenPolicies.map(\.id) == [
            originalIDs[1],
            originalIDs[2],
            originalIDs[0],
        ])

        let reloaded = MonitorSettings(defaults: defaults)
        #expect(reloaded.lockScreenPolicies.map(\.id) == settings.lockScreenPolicies.map(\.id))
    }

    @Test func defaultThemePreference() {
        let settings = MonitorSettings()
        #expect(settings.themePreference == .system)
    }

    @Test func defaultLanguagePreference() {
        let settings = MonitorSettings()
        #expect(settings.languagePreference == .system)
    }

    @Test func defaultCodexRefreshInterval() {
        let defaults = UserDefaults(suiteName: "defaultCodexRefreshInterval")!
        defaults.removePersistentDomain(forName: "defaultCodexRefreshInterval")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.codexRefreshIntervalMinutes == 5)
        #expect(settings.codexAdaptiveRefreshIntervalMinutes == 1)
    }

    @Test func codexHeaderDetailPreferencePersists() {
        let suite = "codexHeaderDetailPreferencePersists"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let settings = MonitorSettings(defaults: defaults)
        #expect(settings.codexHeaderDetailPreference == .plan)
        settings.codexHeaderDetailPreference = .remaining

        let reloaded = MonitorSettings(defaults: defaults)
        #expect(reloaded.codexHeaderDetailPreference == .remaining)
    }

    @Test func codexResetCreditsIsOptionalByDefault() {
        let suite = "codexResetCreditsIsOptionalByDefault"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let settings = MonitorSettings(defaults: defaults)

        #expect(!settings.isMetricEnabled("reset-credits", for: .codex))
    }

    @Test func codexActiveTasksAreEnabledByDefault() {
        let suite = "codexActiveTasksAreEnabledByDefault"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.isMetricEnabled("active-tasks", for: .codex))
    }

    @Test func codexRefreshIntervalLoadsPersistedValue() {
        let suite = "codexRefreshIntervalLoadsPersistedValue"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(10.0, forKey: "settings.codexRefreshIntervalMinutes")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.codexRefreshIntervalMinutes == 10)
    }

    @Test func codexAdaptiveRefreshIntervalLoadsPersistedValue() {
        let suite = "codexAdaptiveRefreshIntervalLoadsPersistedValue"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(2.0, forKey: "settings.codexAdaptiveRefreshIntervalMinutes")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.codexAdaptiveRefreshIntervalMinutes == 2)
        settings.codexAdaptiveRefreshIntervalMinutes = 3

        let reloaded = MonitorSettings(defaults: defaults)
        #expect(reloaded.codexAdaptiveRefreshIntervalMinutes == 3)
    }

    @Test func numericPreferencesAreValidatedWhenLoaded() {
        let suite = "numericPreferencesAreValidatedWhenLoaded"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0.1, forKey: "settings.codexRefreshIntervalMinutes")
        defaults.set(120.0, forKey: "settings.codexAdaptiveRefreshIntervalMinutes")
        defaults.set(Double.nan, forKey: "settings.display.brightnessKeyStepPercent")
        defaults.set(0.0, forKey: "settings.mouse.dpi")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.codexRefreshIntervalMinutes == 1)
        #expect(settings.codexAdaptiveRefreshIntervalMinutes == 60)
        #expect(settings.brightnessKeyStepPercent == 5)
        #expect(settings.mouseDPI == 200)
        #expect(settings.codexRefreshIntervalMinutes.isFinite)
        #expect(settings.codexAdaptiveRefreshIntervalMinutes.isFinite)
    }

    @Test func displayModuleIsVisibleByDefault() {
        let defaults = UserDefaults(suiteName: "displayModuleIsVisibleByDefault")!
        defaults.removePersistentDomain(forName: "displayModuleIsVisibleByDefault")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.displayModuleVisible)
        #expect(settings.displayCapabilitiesEnabled)
    }

    @Test func displayCapabilitiesPreferencePersists() {
        let suite = "displayCapabilitiesPreferencePersists"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)

        settings.displayCapabilitiesEnabled = false

        let reloaded = MonitorSettings(defaults: defaults)
        #expect(!reloaded.displayCapabilitiesEnabled)
    }

    @Test func codexModuleAppearsForExistingVisibleModuleSettings() {
        let suite = "codexModuleAppearsForExistingVisibleModuleSettings"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(["cpu", "gpu", "memory", "battery"], forKey: "settings.visibleKinds")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.isVisible(.codex))
    }

    @Test func removedModulesAreIgnoredInPersistedVisibility() {
        let suite = "removedModulesAreIgnoredInPersistedVisibility"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(["cpu", "storage", "network"], forKey: "settings.visibleKinds")
        defaults.set(true, forKey: "settings.codexVisibilityMigrated")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.visibleKinds == [.cpu])
    }

    @Test func removedNetworkRingSourceFallsBackToCombined() {
        let suite = "removedNetworkRingSourceFallsBackToCombined"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set("network", forKey: "settings.ringSource")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.ringSource == .combined)
    }

    @Test func visibilityToggle() {
        let settings = MonitorSettings()
        settings.setVisible(false, for: .cpu)
        #expect(!settings.isVisible(.cpu))
        settings.setVisible(true, for: .cpu)
        #expect(settings.isVisible(.cpu))
    }

    @Test func metricSelectionCapsAtFourItems() {
        let defaults = UserDefaults(suiteName: "metricSelectionCapsAtFourItems")!
        defaults.removePersistentDomain(forName: "metricSelectionCapsAtFourItems")
        let settings = MonitorSettings(defaults: defaults)

        settings.setMetric("system", enabled: true, for: .cpu)
        settings.setMetric("user", enabled: true, for: .cpu)
        settings.setMetric("idle", enabled: true, for: .cpu)
        settings.setMetric("temperature", enabled: true, for: .cpu)
        settings.setMetric("temperature-status", enabled: true, for: .cpu)
        settings.setMetric("missing", enabled: true, for: .cpu)

        #expect(settings.isMetricEnabled("system", for: .cpu))
        #expect(settings.isMetricEnabled("user", for: .cpu))
        #expect(settings.isMetricEnabled("idle", for: .cpu))
        #expect(settings.isMetricEnabled("temperature", for: .cpu))
        #expect(!settings.isMetricEnabled("temperature-status", for: .cpu))
        #expect(!settings.isMetricEnabled("missing", for: .cpu))
        #expect(!settings.canEnableMetric("missing", for: .cpu))
    }

    @Test func codexMetricSelectionHasNoCountLimit() {
        let suite = "codexMetricSelectionHasNoCountLimit"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)

        for metric in MonitorKind.codex.availableMetrics {
            settings.setMetric(metric.id, enabled: true, for: .codex)
        }

        #expect(MonitorKind.codex.availableMetrics.allSatisfy {
            settings.isMetricEnabled($0.id, for: .codex)
        })
        #expect(!settings.canEnableMetric("missing", for: .codex))
        settings.setMetric("missing", enabled: true, for: .codex)
        #expect(!settings.isMetricEnabled("missing", for: .codex))
    }

    @Test func batteryMetricSelectionHasNoCountLimit() {
        let suite = "batteryMetricSelectionHasNoCountLimit"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)

        for metric in MonitorKind.battery.availableMetrics {
            settings.setMetric(metric.id, enabled: true, for: .battery)
        }

        #expect(MonitorSettings.enabledMetricLimit(for: .battery) == nil)
        #expect(MonitorKind.battery.availableMetrics.allSatisfy {
            settings.isMetricEnabled($0.id, for: .battery)
        })
    }

    @Test func legacyBatteryPowerMetricsMigrateToOnePowerFlowOption() {
        let suite = "legacyBatteryPowerMetricsMigrateToOnePowerFlowOption"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(
            ["adapter-input", "system-load", "battery-flow", "health"],
            forKey: "settings.enabledMetrics.battery"
        )

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.isMetricEnabled("power-flow", for: .battery))
        #expect(settings.isMetricEnabled("health", for: .battery))
        #expect(!settings.isMetricEnabled("adapter-input", for: .battery))
        #expect(!settings.isMetricEnabled("system-load", for: .battery))
        #expect(!settings.isMetricEnabled("battery-flow", for: .battery))
    }

    @Test func codexActiveTaskMigrationRunsOnlyOnce() {
        let suite = "codexActiveTaskMigrationRunsOnlyOnce"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(["five-hour", "weekly"], forKey: "settings.enabledMetrics.codex")

        let migrated = MonitorSettings(defaults: defaults)
        #expect(migrated.isMetricEnabled("active-tasks", for: .codex))
        migrated.setMetric("active-tasks", enabled: false, for: .codex)

        let reloaded = MonitorSettings(defaults: defaults)
        #expect(!reloaded.isMetricEnabled("active-tasks", for: .codex))
    }

    @Test func migrationsSurviveReloadWithoutAnySettingsEdits() {
        let suite = "migrationsSurviveReloadWithoutAnySettingsEdits"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["cpu"], forKey: "settings.visibleKinds")
        defaults.set(["five-hour", "weekly"], forKey: "settings.enabledMetrics.codex")

        let initial = MonitorSettings(defaults: defaults)
        let reloaded = MonitorSettings(defaults: defaults)
        #expect(initial.visibleKinds == reloaded.visibleKinds)
        #expect(reloaded.isVisible(.codex))
        #expect(reloaded.isMetricEnabled(.activeTasks, for: .codex))
        #expect(reloaded.isMetricEnabled(.weeklyReset, for: .codex))
        #expect(initial.enabledMetrics == reloaded.enabledMetrics)
    }

    @Test func disablingEveryMetricSurvivesReload() {
        let suite = "disablingEveryMetricSurvivesReload"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MonitorSettings(defaults: defaults)
        for kind in MonitorKind.allCases {
            for metric in kind.availableMetrics {
                settings.setMetric(metric.id, enabled: false, for: kind)
            }
        }

        let reloaded = MonitorSettings(defaults: defaults)
        for kind in MonitorKind.allCases {
            #expect(reloaded.enabledMetrics[kind]?.isEmpty == true)
            #expect(kind.availableMetrics.allSatisfy { !reloaded.isMetricEnabled($0.id, for: kind) })
        }
    }

    @Test func weeklyResetMetricIsEnabledAndMigratedForExistingCodexSelections() {
        let suite = "weeklyResetMetricIsEnabledAndMigratedForExistingCodexSelections"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(["five-hour", "five-hour-reset", "weekly"], forKey: "settings.enabledMetrics.codex")

        let migrated = MonitorSettings(defaults: defaults)
        #expect(migrated.isMetricEnabled("weekly-reset", for: .codex))
        #expect(migrated.enabledMetrics[.codex]?.contains("weekly-reset") == true)

        migrated.setMetric("weekly-reset", enabled: false, for: .codex)
        let reloaded = MonitorSettings(defaults: defaults)
        #expect(!reloaded.isMetricEnabled("weekly-reset", for: .codex))
    }

    @Test func memoryDefaultsShowCompressed() {
        let defaults = UserDefaults(suiteName: "memoryDefaultsShowCompressed")!
        defaults.removePersistentDomain(forName: "memoryDefaultsShowCompressed")
        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.isMetricEnabled("compressed", for: .memory))
    }

    @Test func legacyGPUTemperaturePreferenceIsRemoved() {
        let defaults = UserDefaults(suiteName: "legacyGPUTemperaturePreferenceIsRemoved")!
        defaults.removePersistentDomain(forName: "legacyGPUTemperaturePreferenceIsRemoved")
        defaults.set(["gpu-memory", "allocated", "render", "tiler", "temperature"],
                     forKey: "settings.enabledMetrics.gpu")
        let settings = MonitorSettings(defaults: defaults)

        #expect(!settings.isMetricEnabled("temperature", for: .gpu))
        #expect(!settings.canEnableMetric("temperature", for: .gpu))
        #expect(settings.enabledMetrics[.gpu] == ["gpu-memory", "allocated", "render", "tiler"])
        #expect(defaults.array(forKey: "settings.enabledMetrics.gpu") as? [String]
            == ["allocated", "gpu-memory", "render", "tiler"])
    }

    @Test func hidingModulePreservesItsSelectionsForWhenItIsShownAgain() {
        let suite = "hidingModulePreservesItsSelectionsForWhenItIsShownAgain"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MonitorSettings(defaults: defaults)
        settings.setMetric("tiler", enabled: true, for: .gpu)
        let selected = settings.enabledMetrics[.gpu]

        settings.setVisible(false, for: .gpu)
        #expect(!settings.isVisible(.gpu))
        #expect(settings.enabledMetrics[.gpu] == selected)

        settings.setVisible(true, for: .gpu)
        #expect(settings.isVisible(.gpu))
        #expect(settings.enabledMetrics[.gpu] == selected)
    }

    @Test func codexPlanCanBeSelectedForTheDetailGrid() {
        let defaults = UserDefaults(suiteName: "codexPlanCanBeSelectedForTheDetailGrid")!
        defaults.removePersistentDomain(forName: "codexPlanCanBeSelectedForTheDetailGrid")
        let settings = MonitorSettings(defaults: defaults)

        #expect(MonitorKind.codex.availableMetrics.contains { $0.id == "plan" })
        #expect(!settings.isMetricEnabled("plan", for: .codex))
        #expect(settings.canEnableMetric("plan", for: .codex))
        settings.setMetric("plan", enabled: true, for: .codex)
        #expect(settings.isMetricEnabled("plan", for: .codex))
    }

    @Test func resetAllRemovesPersistedMetricSelections() {
        let suite = "resetAllRemovesPersistedMetricSelections"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(["used"], forKey: "settings.enabledMetrics.memory")

        let settings = MonitorSettings(defaults: defaults)
        settings.resetAll()

        #expect(defaults.object(forKey: "settings.enabledMetrics.memory") == nil)
        let reloaded = MonitorSettings(defaults: defaults)
        #expect(reloaded.isMetricEnabled("compressed", for: .memory))
    }

    @Test func mouseControlDefaultsAreLowOverhead() {
        let defaults = UserDefaults(suiteName: "mouseControlDefaultsAreLowOverhead")!
        defaults.removePersistentDomain(forName: "mouseControlDefaultsAreLowOverhead")
        let settings = MonitorSettings(defaults: defaults)

        #expect(!settings.mouseControlEnabled)
        #expect(settings.mouseDPIOnDemandEnabled)
        #expect(settings.mouseDPI == 1600)
        #expect(settings.mouseAction(for: .middle) == .passThrough)
        #expect(settings.mouseAction(for: .gesture) == .passThrough)
        #expect(settings.mouseAction(for: .back) == .paste)
        #expect(settings.mouseAction(for: .forward) == .launchpad)
        #expect(settings.brightnessKeyStepPercent == 5)
    }

    @Test func mouseButtonMappingLoadsPersistedValues() {
        let suite = "mouseButtonMappingLoadsPersistedValues"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: "settings.mouse.controlEnabled")
        defaults.set(MouseButtonAction.copy.rawValue, forKey: "settings.mouse.action.middle")

        let settings = MonitorSettings(defaults: defaults)

        #expect(settings.mouseControlEnabled)
        #expect(settings.mouseAction(for: .middle) == .copy)
    }

    @Test func customMouseShortcutPersistsPerButton() {
        let suite = "customMouseShortcutPersistsPerButton"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = MonitorSettings(defaults: defaults)
        let shortcut = MouseKeyboardShortcut(
            keyCode: 40,
            modifiers: [.control, .option, .command],
            keyLabel: "K"
        )

        settings.setMouseAction(.customShortcut, for: .back)
        settings.setMouseCustomShortcut(shortcut, for: .back)

        let reloaded = MonitorSettings(defaults: defaults)
        #expect(reloaded.mouseMapping(for: .back) == MouseButtonMapping(
            action: .customShortcut,
            shortcut: shortcut
        ))
        #expect(shortcut.displayText == "⌃⌥⌘K")
        #expect(reloaded.mouseMapping(for: .forward).shortcut == nil)
    }
}
