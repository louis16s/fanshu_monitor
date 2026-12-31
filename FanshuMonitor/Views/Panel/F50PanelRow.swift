import SwiftUI

struct F50PanelRow: View {
    @ObservedObject var monitor: F50Monitor
    let theme: MonitorPanelTheme
    let metrics: Set<F50Metric>
    var header: F50HeaderPreference = .remaining
    let expanded: Bool
    let toggle: () -> Void
    @Environment(\.openSettings) private var openSettings
    @Environment(\.locale) private var locale

    static func detailRows(_ selected: Set<F50Metric>, data: F50Readings, locale: Locale) -> [MonitorMetric] {
        var names = Set<String>()
        return F50Metric.allCases.compactMap { metric in
            guard selected.contains(metric) else { return nil }
            let name = metric.panelTitle(in: data, locale: locale)
            // Auto and a pinned radio may resolve to the same metric.
            guard names.insert(name).inserted else { return nil }
            return MonitorMetric(name: MetricID(rawValue: name), value: metric.value(in: data, locale: locale))
        }
    }

    static func signalBars(_ count: UInt64, palette: MonitorPalette) -> some View {
        let tint = palette.signalTint(for: count)
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<5, id: \.self) { bar in
                Capsule()
                    .fill(UInt64(bar) < count ? tint : palette.trackFill)
                    .frame(width: 3, height: CGFloat(4 + 2 * bar))
            }
        }
    }

    var body: some View {
        if monitor.isDetected { content }
    }

    private var content: some View {
        let data = monitor.readings
        let connected = monitor.state == .connected
        let canExpand = connected && !metrics.isEmpty
        return VStack(spacing: 0) {
            Button {
                if canExpand {
                    toggle()
                } else if monitor.state == .connecting || monitor.isForgettingPassword {
                    return
                } else if !connected, monitor.canConnectSaved {
                    monitor.connectSaved()
                } else {
                    if !connected { monitor.isSignInPresented = true }
                    SettingsWindowPresenter.open(openSettings, tab: .f50)
                }
            } label: {
                PanelModuleHeader(
                    title: header == .hidden ? "F50" : "F50:",
                    value: header.value(in: data, locale: locale),
                    titleColor: theme.primaryText, valueColor: theme.valueText
                ) {
                    PanelModuleIcon(systemName: "antenna.radiowaves.left.and.right", color: .teal)
                } trailing: {
                    if connected, header.showsBars, let bars = data.signal.bars {
                        Self.signalBars(bars, palette: theme.palette)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(F50Metric.signalBars.value(in: data, locale: locale))
                    }
                    if canExpand {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.captionText)
                            .frame(width: 18, height: 18)
                            .rotationEffect(.degrees(expanded ? 0 : -90))
                    } else {
                        HStack(spacing: 4) {
                            if !connected {
                                Text(monitor.state != .connecting && monitor.canConnectSaved ? "f50.connect" : monitor.state.label)
                                    .lineLimit(1)
                            }
                            Image(systemName: "chevron.right")
                                .frame(width: 18, height: 18)
                        }
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("panel.f50.header")
            if canExpand, expanded {
                let rows = Self.detailRows(metrics, data: data, locale: locale)
                PanelDetailList(maximumHeight: 150, scrollIdentifier: "panel.f50.metrics") {
                    MetricDetailGrid(metrics: rows, kind: nil, theme: theme)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 9)
                .transition(.panelDetailDisclosure)
            }
        }
        .glassEffect(.regular.tint(theme.palette.neutralGlassTint), in: .rect(cornerRadius: MonitorConstants.rowCornerRadius))
    }
}
