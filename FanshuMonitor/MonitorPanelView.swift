import AppKit
import Combine
import SwiftUI

struct MonitorPanelView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var settings: MonitorSettings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings
    @Namespace private var glassNamespace
    @ObservedObject private var panelExpansionState: PanelExpansionState
    @State private var moduleHeightLimit: CGFloat = 720

    init(store: MonitorStore, settings: MonitorSettings) {
        self.store = store
        self.settings = settings
        panelExpansionState = store.panelExpansionState
    }

    var body: some View {
        WindowResidentContent(releasesContentWhenHidden: store.unloadHiddenPanel, onVisibilityChanged: { visible in
            if visible { updateModuleHeightLimit() }
            store.setPanelVisible(visible)
        }) {
            panelContent
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            if store.isPanelVisible { updateModuleHeightLimit() }
        }
        .containerBackground(.clear, for: .window)
        .background(TransparentWindowBackground(colorSchemeOverride: settings.themePreference.colorScheme))
    }

    private func updateModuleHeightLimit() {
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        // Reserve the header, inter-row spacing, panel insets and menu window margins.
        moduleHeightLimit = max(160, screen.visibleFrame.height - 28 - 7 - 18 - 16)
    }

    private var panelContent: some View {
        let theme = MonitorPanelTheme(
            palette: MonitorPalette(
                colorScheme: colorScheme
            )
        )

        return GlassEffectContainer(spacing: 8) {
            VStack(spacing: 7) {
                header(theme: theme)

                PanelDetailList(maximumHeight: moduleHeightLimit, scrollIdentifier: "panel.modules") {
                    VStack(spacing: 7) {
                        ForEach(store.modules) { module in
                            row(for: module, theme: theme)
                                .glassEffectID("metric-\(module.kind.id)", in: glassNamespace)
                        }

                        if settings.f50Enabled, let monitor = store.f50 {
                            F50PanelRow(monitor: monitor, theme: theme, metrics: settings.f50Metrics,
                                        header: settings.f50HeaderPreference, expanded: panelExpansionState.isExpanded(.f50)) {
                                withAnimation(.smooth(duration: 0.18)) { panelExpansionState.toggle(.f50) }
                            }
                            .glassEffectID("f50", in: glassNamespace)
                        }

                        if settings.displayModuleVisible {
                            DisplayControlsSection(
                                settings: settings,
                                controller: store.displayController,
                                isExpanded: panelExpansionState.isExpanded(.display)
                            ) {
                                panelExpansionState.toggle(.display)
                            }
                            .glassEffectID("display-controls", in: glassNamespace)
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .frame(width: MonitorConstants.panelWidth)
            .background(panelBackgroundColor)
        }
    }

    private var panelBackgroundColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.35)
            : Color.white.opacity(0.45)
    }

    private func header(theme: MonitorPanelTheme) -> some View {
        HStack(spacing: 6) {
            HStack(spacing: 7) {
                PanelLiveStatusDot(
                    color: theme.liveDot(for: store.haloRingLoadLevel),
                    isActive: store.isPanelVisible
                )

                Text("番薯 Monitor")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.primaryText)

                Text("v\(appVersion)")
                    .panelMonoFont(size: 9, weight: .medium)
                    .foregroundStyle(theme.captionText)
            }

            Spacer(minLength: 4)

            headerButton("lock.fill", help: "shortcut.lock-screen.title", theme: theme) {
                store.lockScreenController.lockNow()
            }

            headerButton("gearshape", help: "panel.settings", theme: theme) {
                SettingsWindowPresenter.open(openSettings)
            }
            .accessibilityIdentifier("panel.settings.button")

            headerButton("power", help: "menu.quit", theme: theme) {
                NSApp.terminate(nil)
            }

            Text(timeString)
                .panelMonoFont(size: 10, weight: .medium)
                .foregroundStyle(theme.captionText)
                .frame(minWidth: 34, alignment: .trailing)
                .padding(.leading, 3)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
    }

    private func headerButton(
        _ symbol: String,
        help: LocalizedStringKey,
        theme: MonitorPanelTheme,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.secondaryText)
                .frame(width: 24, height: 24)
                .background(theme.trackFill, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(help))
        .accessibilityLabel(Text(help))
    }

    @ViewBuilder
    private func row(for module: MonitorModule, theme: MonitorPanelTheme) -> some View {
        switch module.kind {
        case .cpu, .gpu, .memory:
            MetricGlassRow(
                module: module,
                theme: theme,
                detail: module.summary,
                samples: module.samples,
                details: enabledMetrics(for: module),
                isExpanded: panelExpansionState.isExpanded(.module(module.kind))
            ) {
                toggleExpansion(for: module.kind)
            }
        case .battery:
            BatteryGlassRow(
                module: module,
                theme: theme,
                details: enabledMetrics(for: module),
                isPanelVisible: store.isPanelVisible,
                isExpanded: panelExpansionState.isExpanded(.module(module.kind))
            ) {
                toggleExpansion(for: module.kind)
            }
        case .codex:
            let presentation = CodexQuotaPresentation(metrics: module.metrics)
            MetricGlassRow(
                module: module,
                theme: theme,
                detail: codexHeaderDetail(for: module, presentation: presentation),
                details: enabledMetrics(for: module),
                codexQuota: presentation,
                codexTasks: settings.isMetricEnabled(.activeTasks, for: .codex)
                    ? store.codexTasks
                    : [],
                isExpanded: panelExpansionState.isExpanded(.module(module.kind))
            ) {
                toggleExpansion(for: module.kind)
            }
        }
    }

    private func enabledMetrics(for module: MonitorModule) -> [MonitorMetric] {
        let enabledIds = settings.enabledMetrics[module.kind] ?? defaultMetricIds(for: module.kind)
        let resolvedIds = module.kind.resolvedPanelMetricIDs(from: enabledIds)
        return module.metrics.filter { resolvedIds.contains($0.name) }
    }

    private func codexHeaderDetail(for module: MonitorModule, presentation: CodexQuotaPresentation) -> String {
        switch settings.codexHeaderDetailPreference {
        case .plan:
            return module.metrics.first { $0.name == .plan }?.value ?? module.summary
        case .remaining:
            if presentation.hasFiveHourQuota {
                return "5H \(presentation.fiveHourText)"
            }
            guard presentation.hasWeeklyQuota else { return "--" }
            return "\(String(localized: "metric.codex.weekly")) \(presentation.weeklyText)"
        }
    }

    private func defaultMetricIds(for kind: MonitorKind) -> Set<MetricID> {
        Set(kind.availableMetrics.filter { $0.isDefault }.map { $0.id })
    }

    private func toggleExpansion(for kind: MonitorKind) {
        withAnimation(.smooth(duration: 0.18)) {
            panelExpansionState.toggle(.module(kind))
        }
    }

    private var timeString: String {
        Self.panelTimeFormatter.string(from: Date())
    }

    private var appVersion: String {
        AppVersion.current
    }

    private static let panelTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

private struct PanelLiveStatusDot: View {
    let color: Color
    let isActive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if isActive && !reduceMotion {
                Circle()
                    .fill(color)
                    .phaseAnimator([false, true]) { dot, expanded in
                        dot
                            .opacity(expanded ? 1 : 0.5)
                            .scaleEffect(expanded ? 1 : 0.85)
                    } animation: { _ in
                        .easeInOut(duration: 1.8)
                    }
            } else {
                Circle()
                    .fill(color)
            }
        }
        .frame(width: 6, height: 6)
        .accessibilityHidden(true)
    }
}
