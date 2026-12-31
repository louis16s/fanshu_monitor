import SwiftUI

struct ModuleSettingsView: View {
    let kind: MonitorKind
    @ObservedObject var settings: MonitorSettings
    @Environment(\.locale) private var locale

    var body: some View {
        SettingsPage {
            SettingsGroup(String(localized: "settings.modules")) {
                SettingsRow(title: String(localized: "settings.show-in-panel")) {
                    Toggle("", isOn: Binding(
                        get: { settings.isVisible(kind) },
                        set: { settings.setVisible($0, for: kind) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
            }

            Group {
                if kind == .codex {
                    SettingsGroup("Codex") {
                        SettingsRow(
                            title: String(localized: "settings.header-value", locale: locale),
                            subtitle: String(localized: "settings.codex-header.subtitle")
                        ) {
                            Picker("", selection: $settings.codexHeaderDetailPreference) {
                                ForEach(CodexHeaderDetailPreference.allCases) { preference in
                                    Text(preference.title).tag(preference)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 154)
                        }

                        SettingsDivider()

                        SettingsRow(
                            title: String(localized: "settings.codex-refresh-interval"),
                            subtitle: String(localized: "settings.codex-refresh-interval.subtitle")
                        ) {
                            Stepper(value: $settings.codexRefreshIntervalMinutes, in: 1...60, step: 1) {
                                Text(codexRefreshIntervalText)
                                    .monospacedDigit()
                            }
                            .fixedSize()
                        }

                        SettingsDivider()

                        SettingsRow(
                            title: String(localized: "settings.codex-adaptive-refresh-interval"),
                            subtitle: String(localized: "settings.codex-adaptive-refresh-interval.subtitle")
                        ) {
                            Stepper(value: $settings.codexAdaptiveRefreshIntervalMinutes, in: 1...60, step: 1) {
                                Text(codexAdaptiveRefreshIntervalText)
                                    .monospacedDigit()
                            }
                            .fixedSize()
                        }
                        SettingsDivider()
                        MonitorAlertSettingsRow(
                            title: MonitorNotifications.text("codex.recovery.title", locale: locale),
                            detail: MonitorNotifications.text("codex.recovery.detail", locale: locale),
                            identifier: "settings.codex.recovery",
                            enabled: $settings.codexRecoveryAlertsEnabled
                        ) { settings.isVisible(.codex) }
                    }

                    CodexProxySettingsGroup(settings: settings)
                }

                if kind == .battery {
                    SettingsGroup(String(localized: "settings.power-flow")) {
                        SettingsRow(
                            title: String(localized: "settings.power-flow.show"),
                            subtitle: String(localized: "settings.power-flow.subtitle")
                        ) {
                            Toggle(
                                "",
                                isOn: Binding(
                                    get: { settings.isMetricEnabled("power-flow", for: .battery) },
                                    set: { settings.setMetric("power-flow", enabled: $0, for: .battery) }
                                )
                            )
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }
                    }
                }

                SettingsGroup(
                    kind == .codex
                        ? String(localized: "settings.codex-limits") : String(localized: "settings.metrics")
                ) {
                    ForEach(Array(displayedMetrics.enumerated()), id: \.element.id) { index, metric in
                        let isSelected = settings.isMetricEnabled(metric.id, for: kind)
                        MetricSelectionRow(
                            title: metric.title,
                            subtitle: metric.subtitle,
                            isSelected: isSelected,
                            isEnabled: settings.canEnableMetric(metric.id, for: kind)
                        ) {
                            settings.setMetric(metric.id, enabled: !isSelected, for: kind)
                        }

                        if index < displayedMetrics.count - 1 {
                            SettingsDivider()
                        }
                    }

                    if let limit = MonitorSettings.enabledMetricLimit(for: kind),
                        displayedMetrics.count > limit
                    {
                        SettingsDivider()

                        HStack {
                            Text(
                                String(localized: "settings.metrics-limit") + "\(limit)"
                                    + String(localized: "settings.metrics-limit-suffix")
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                    }
                }

                if kind == .codex,
                    let activeTasksMetric = kind.availableMetrics.first(where: { $0.id == "active-tasks" })
                {
                    SettingsGroup(String(localized: "settings.codex-activity")) {
                        let isSelected = settings.isMetricEnabled(activeTasksMetric.id, for: kind)
                        MetricSelectionRow(
                            title: String(localized: "settings.codex-active-tasks"),
                            subtitle: String(localized: "settings.codex-active-tasks.subtitle"),
                            isSelected: isSelected,
                            isEnabled: true
                        ) {
                            settings.setMetric(activeTasksMetric.id, enabled: !isSelected, for: kind)
                        }
                    }
                }
            }
            .opacity(settings.isVisible(kind) ? 1 : 0.48)
            .disabled(!settings.isVisible(kind))
        }
    }

    private var displayedMetrics: [MetricSwitch] {
        kind.primarySettingsMetrics
    }

    private var codexRefreshIntervalText: String {
        String(
            format: String(localized: "settings.minutes-format"),
            Int(settings.codexRefreshIntervalMinutes)
        )
    }

    private var codexAdaptiveRefreshIntervalText: String {
        String(
            format: String(localized: "settings.minutes-format"),
            Int(settings.codexAdaptiveRefreshIntervalMinutes)
        )
    }
}

private struct CodexProxySettingsGroup: View {
    @ObservedObject var settings: MonitorSettings
    @State private var validationState: ValidationState?
    @State private var validationTask: Task<Void, Never>?

    private enum ValidationState: Equatable {
        case checking
        case connected
        case failed
    }

    var body: some View {
        SettingsGroup(String(localized: "settings.codex-proxy")) {
            SettingsRow(title: String(localized: "settings.codex-proxy.enabled")) {
                HStack(spacing: 12) {
                    Picker("", selection: $settings.codexLocalProxyType) {
                        ForEach(CodexUsageProxyType.allCases) { proxyType in
                            Text(proxyType.title).tag(proxyType)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 142)

                    Toggle("", isOn: Binding(
                        get: { settings.codexLocalProxyEnabled },
                        set: setProxyEnabled
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                }
            }

            if settings.codexLocalProxyEnabled {
                SettingsDivider()

                SettingsRow(title: String(localized: "settings.codex-proxy.address")) {
                    HStack(spacing: 8) {
                        TextField("127.0.0.1", text: $settings.codexLocalProxyHost)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 112)
                            .onSubmit(validateCurrentConfiguration)
                        Text(":")
                            .foregroundStyle(.secondary)
                        TextField(
                            "10808",
                            value: $settings.codexLocalProxyPort,
                            format: IntegerFormatStyle<Int>.number.grouping(.never)
                        )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 68)
                        .onChange(of: settings.codexLocalProxyPort) { _, newValue in
                            let port = min(65535, max(1, newValue))
                            if port != newValue { settings.codexLocalProxyPort = port }
                        }
                        .onSubmit(validateCurrentConfiguration)
                    }
                }
            }

            if let validationState {
                SettingsDivider()
                HStack(spacing: 8) {
                    if validationState == .checking {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: validationState == .connected ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(validationState == .connected ? .green : .orange)
                    }
                    Text(validationMessage(for: validationState))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
        .onChange(of: settings.codexLocalProxyType) { _, _ in
            if settings.codexLocalProxyEnabled { validateCurrentConfiguration() }
        }
        .onDisappear {
            validationTask?.cancel()
            if validationState == .checking { settings.codexLocalProxyEnabled = false }
        }
    }

    private func setProxyEnabled(_ enabled: Bool) {
        validationTask?.cancel()
        validationState = nil
        guard enabled else {
            settings.codexLocalProxyEnabled = false
            return
        }
        settings.codexLocalProxyEnabled = true
        validateCurrentConfiguration()
    }

    private func validateCurrentConfiguration() {
        validationTask?.cancel()
        validationState = .checking
        let configuration = CodexUsageProxySettings(
            enabled: true,
            host: settings.codexLocalProxyHost,
            port: settings.codexLocalProxyPort,
            type: settings.codexLocalProxyType.rawValue
        )
        validationTask = Task {
            let isValid = await CodexProxyValidator.validate(configuration)
            guard !Task.isCancelled else { return }
            settings.codexLocalProxyEnabled = isValid
            validationState = isValid ? .connected : .failed
        }
    }

    private func validationMessage(for state: ValidationState) -> String {
        switch state {
        case .checking: String(localized: "settings.codex-proxy.checking")
        case .connected: String(localized: "settings.codex-proxy.connected")
        case .failed: String(localized: "settings.codex-proxy.failed")
        }
    }
}

private struct MetricSelectionRow: View {
    let title: String
    var subtitle: String? = nil
    let isSelected: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(isEnabled ? .primary : .secondary)

                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 16)

                if isSelected {
                    Text("settings.visible")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(minHeight: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}

struct DisplayModuleSettingsView: View {
    @ObservedObject var settings: MonitorSettings
    var body: some View {
        SettingsPage {
            SettingsGroup("显示范围") {
                SettingsRow(title: "包含内建显示器", subtitle: "关闭后面板只显示外接屏") {
                    Toggle("", isOn: $settings.showBuiltInDisplays)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }

            SettingsGroup("控制项") {
                SettingsRow(title: "亮度", subtitle: "支持内建屏系统亮度与外接屏 DDC 亮度") {
                    Toggle("", isOn: $settings.displayBrightnessControlEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                SettingsDivider()

                SettingsRow(title: "低亮度软件调光", subtitle: "DDC 到达最低亮度后，用屏幕遮罩继续变暗") {
                    Toggle("", isOn: $settings.displaySoftwareDimmingEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                SettingsDivider()

                SettingsRow(title: "音量", subtitle: "不需要显示器音量控制时可以关闭") {
                    Toggle("", isOn: $settings.displayVolumeControlEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                SettingsDivider()

                SettingsRow(title: "对比度", subtitle: "部分显示器支持 DDC 对比度") {
                    Toggle("", isOn: $settings.displayContrastControlEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }

            SettingsGroup("亮度键") {
                SettingsRow(title: "接管 F1/F2", subtitle: "鼠标在可控外接屏上时拦截亮度键，否则交还系统") {
                    Toggle("", isOn: $settings.brightnessKeyInterceptionEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                SettingsDivider()

                SettingsRow(title: "系统亮度浮层", subtitle: "使用原生 OSD，并显示在正在调整的屏幕上") {
                    Toggle("", isOn: $settings.displayNativeOSDEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                SettingsDivider()

                SettingsRow(title: "亮度步进", subtitle: "F1/F2 每次调整的百分比") {
                    BrightnessStepControl(value: $settings.brightnessKeyStepPercent)
                }
            }

            SettingsGroup("面板显示") {
                SettingsRow(title: "显示器能力", subtitle: "显示分辨率、刷新率、动态范围与色彩空间") {
                    Toggle("", isOn: $settings.displayCapabilitiesEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }

                SettingsDivider()

                SettingsRow(title: "显示可用性提示", subtitle: "显示“亮度可用/不可用原因”等诊断文字") {
                    Toggle("", isOn: $settings.displayAvailabilityHintsEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }
        }
    }
}

private struct BrightnessStepControl: View {
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 8) {
            Button {
                value = max(1, value - 1)
            } label: {
                Image(systemName: "minus")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .disabled(value <= 1)

            Text("\(Int(value.rounded()))%")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .frame(width: 38)

            Button {
                value = min(20, value + 1)
            } label: {
                Image(systemName: "plus")
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.bordered)
            .disabled(value >= 20)
        }
    }
}
