import Foundation
import AppKit
import SwiftUI
import Combine
import Testing
@testable import FanshuMonitor

@MainActor
struct SparklineRenderingTests {
    @Test func canvasDrawsSamplesButNotEmptyHistory() throws {
        for samples in [[Double](), [0], [100], [0, 100, 25, 90]] {
            let renderer = ImageRenderer(
                content: SparklineChart(samples: samples, tint: .orange)
                    .frame(width: 56, height: 18)
            )
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            #expect(image.width == 112)
            #expect(image.height == 36)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let painted = (0..<bitmap.pixelsHigh).contains { y in
                (0..<bitmap.pixelsWide).contains { x in
                    (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5
                }
            }
            #expect(painted == !samples.isEmpty)
        }
    }
}

@MainActor
struct CodexPanelLayoutTests {
    @Test func longTaskListsScrollWithinTheModuleAndKeepTheQuotaRows() throws {
        let module = MonitorModule.placeholder(kind: .codex)
        let width = MonitorConstants.panelWidth - 20
        let quota = [MonitorMetric(name: .weekly, value: "64%"),
                     MonitorMetric(name: .weeklyReset, value: "12.31")]
        func layout(_ count: Int, showQuota: Bool = true) -> CGSize {
            let items = (0..<count).map { index in
                CodexTaskProgress(
                    id: String(index), title: String(repeating: "测试长对话标题", count: 12),
                    completedSteps: 1, totalSteps: 3, activeStep: nil
                )
            }
            let view = MetricGlassRow(
                module: module, theme: MonitorPanelTheme(palette: MonitorPalette(colorScheme: .light)),
                detail: "Plus", details: showQuota ? quota : [],
                codexQuota: CodexQuotaPresentation(metrics: quota),
                codexTasks: items, isExpanded: true
            ).frame(width: width)
            let host = NSHostingView(rootView: view)
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        let empty = layout(0)
        let single = layout(1)
        let many = layout(16)
        let more = layout(32)
        #expect(empty.width == width && single.width == width && many.width == width)
        #expect(single.height > empty.height)
        #expect(single.height < empty.height + 65)
        #expect(many.height > single.height + 90)
        #expect(many.height <= empty.height + 200)
        #expect(many == more)
        #expect(many.height > layout(16, showQuota: false).height)
    }
}

struct PanelTransitionSamplingTests {
    @Test func keepsOnlyVisibleGPUWarmupAcrossPanelVisibilityChanges() {
        #expect(MonitorSamplingPolicy.panelTransitionCarryover(visibleKinds: [.cpu, .gpu, .memory]) == [.gpu])
        #expect(MonitorSamplingPolicy.panelTransitionCarryover(visibleKinds: [.cpu, .memory]).isEmpty)
    }
}

@MainActor
@Suite(.serialized)
struct WindowResidentContentTests {
    @Test func rapidReopeningReportsTheCurrentWindowVisibility() async throws {
        let probe = WindowContentProbe()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WindowResidentContent(onVisibilityChanged: {
            probe.isVisible = $0
        }) {
            WindowProbeView(probe: probe)
        })
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        for _ in 0..<10 {
            window.orderFront(nil)
            window.orderOut(nil)
        }
        window.orderFront(nil)
        try await waitUntil { probe.isVisible && probe.mounted == 1 }
        #expect(window.isVisible)
        #expect(probe.resource != nil)
    }

    @Test func retainedPanelContentIsReadyBeforeTheWindowBecomesVisible() async throws {
        let probe = WindowContentProbe()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WindowResidentContent(
            releasesContentWhenHidden: false,
            onVisibilityChanged: { probe.isVisible = $0 }
        ) {
            WindowProbeView(probe: probe)
        })
        window.contentView = host
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        try await waitUntil { probe.mounted == 1 && probe.resource != nil }
        #expect(!window.isVisible)
        let resource = try #require(probe.resource)

        for _ in 0..<3 {
            // Cached content already exists before orderFront and the visibility callback.
            #expect(probe.resource === resource)
            #expect(probe.mounted == 1)
            window.orderFront(nil)
            try await waitUntil { probe.isVisible }
            window.orderOut(nil)
            try await waitUntil { !probe.isVisible }
            #expect(probe.resource === resource)
            #expect(probe.mounted == 1)
            #expect(host.fittingSize == CGSize(width: 320, height: 180))
        }
    }

    @Test func releasesHiddenContentAndRestoresItWithoutShrinkingTheWindow() async throws {
        let probe = WindowContentProbe()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WindowResidentContent(onVisibilityChanged: { visible in
            probe.isVisible = visible
        }) {
            WindowProbeView(probe: probe)
        })
        window.contentView = host
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        for _ in 0..<3 {
            window.orderFront(nil)
            try await waitUntil { probe.isVisible && probe.mounted == 1 }
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize == CGSize(width: 320, height: 180))

            window.orderOut(nil)
            try await waitUntil { !probe.isVisible && probe.mounted == 0 && probe.resource == nil }
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize == CGSize(width: 320, height: 180))
        }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<100 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(predicate(), "Window lifecycle did not settle")
    }
}

@MainActor
private final class WindowContentProbe {
    var isVisible = false
    var mounted = 0
    weak var resource: WindowTestResource?
}

private final class WindowTestResource: ObservableObject {}

private struct WindowProbeView: View {
    let probe: WindowContentProbe
    @StateObject private var resource = WindowTestResource()

    var body: some View {
        Color.clear.frame(width: 320, height: 180)
            .onAppear {
                probe.resource = resource
                probe.mounted += 1
            }
            .onDisappear { probe.mounted -= 1 }
    }
}

@MainActor
struct PanelExpansionStateTests {
    @Test func defaultsToExpandedAndPersistsCollapsedSections() {
        let suite = "PanelExpansionStateTests.defaultsToExpandedAndPersistsCollapsedSections"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let state = PanelExpansionState(defaults: defaults)
        #expect(state.isExpanded(.module(.cpu)))
        #expect(state.isExpanded(.display))

        state.setExpanded(false, for: .module(.cpu))
        state.setExpanded(false, for: .display)

        let restored = PanelExpansionState(defaults: defaults)
        #expect(!restored.isExpanded(.module(.cpu)))
        #expect(!restored.isExpanded(.display))
        #expect(restored.isExpanded(.module(.gpu)))

        restored.toggle(.display)
        #expect(PanelExpansionState(defaults: defaults).isExpanded(.display))
    }

    @Test func ignoresUnknownStoredSectionIdentifiers() {
        let suite = "PanelExpansionStateTests.ignoresUnknownStoredSectionIdentifiers"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(["module.cpu", "removed-module"], forKey: "panel.collapsedSections.v1")

        let state = PanelExpansionState(defaults: defaults)

        #expect(!state.isExpanded(.module(.cpu)))
        #expect(state.collapsedStorageIDs == ["module.cpu"])
    }
}

struct DisplayControlDemandPolicyTests {
    @Test func absentExternalDisplayDoesNotKeepKeyboardOrDDCControlsActive() {
        let resolved = demand(panelVisible: false, sectionExpanded: true,
                              interceptBrightnessKeys: true, hasExternalDisplay: false)
        #expect(!resolved.controllerRequired)
        #expect(resolved.activeControls.isEmpty)
        #expect(!resolved.capabilitiesRequested)
    }

    @Test func builtInPanelKeepsNativeBrightnessButNotExternalControls() {
        let resolved = demand(panelVisible: true, sectionExpanded: true,
                              capabilitiesEnabled: true, interceptBrightnessKeys: true,
                              hasExternalDisplay: false)
        #expect(resolved.controllerRequired)
        #expect(resolved.activeControls == [.brightness])
        #expect(!resolved.capabilitiesRequested)
    }

    @Test func collapsedBuiltInPanelKeepsOnlyLightweightNativeBrightnessSampling() {
        let resolved = demand(
            panelVisible: true,
            sectionExpanded: false,
            hasExternalDisplay: false
        )

        #expect(resolved.activeControls == [.brightness])
        #expect(resolved.nativeBrightnessSyncActive)
        #expect(!resolved.panelControlsActive)
        #expect(!resolved.capabilitiesRequested)
    }

    @Test func missingExternalDisplayDoesNotDisableBuiltInRecovery() {
        let resolved = demand(panelVisible: false, sectionExpanded: false,
                              hasExternalDisplay: false, needsMaintenance: true)
        #expect(resolved.controllerRequired)
        #expect(resolved.activeControls.isEmpty)
    }

    @Test func reconnectRestoresTheConfiguredExternalDemand() {
        let absent = demand(panelVisible: false, sectionExpanded: false,
                            interceptBrightnessKeys: true, hasExternalDisplay: false)
        let connected = demand(panelVisible: false, sectionExpanded: false,
                               interceptBrightnessKeys: true, hasExternalDisplay: true)
        #expect(absent != connected)
        #expect(connected.controllerRequired)
        #expect(connected.activeControls == [.brightness])
    }

    @Test func closedPanelDoesNotLoadDisplayControlsWithoutAnExplicitFeatureDemand() {
        let demand = demand(panelVisible: false, sectionExpanded: true)

        #expect(!demand.controllerRequired)
        #expect(demand.activeControls.isEmpty)
        #expect(!demand.capabilitiesRequested)
    }

    @Test func collapsedDisplaySectionKeepsOnlyLightweightTopologyDiscovery() {
        let demand = demand(panelVisible: true, sectionExpanded: false)

        #expect(demand.controllerRequired)
        #expect(demand.activeControls.isEmpty)
        #expect(!demand.nativeBrightnessSyncActive)
        #expect(!demand.capabilitiesRequested)
    }

    @Test func expandedDisplaySectionLoadsOnlyEnabledControls() {
        let demand = demand(
            panelVisible: true,
            sectionExpanded: true,
            brightnessEnabled: true,
            volumeEnabled: false,
            contrastEnabled: true,
            capabilitiesEnabled: true
        )

        #expect(demand.activeControls == [.brightness, .contrast])
        #expect(demand.capabilitiesRequested)
    }

    @Test func brightnessKeyInterceptionKeepsOnlyBrightnessReadyInTheBackground() {
        let demand = demand(
            panelVisible: false,
            sectionExpanded: false,
            brightnessEnabled: true,
            volumeEnabled: true,
            contrastEnabled: true,
            capabilitiesEnabled: true,
            interceptBrightnessKeys: true
        )

        #expect(demand.controllerRequired)
        #expect(demand.activeControls == [.brightness])
        #expect(!demand.capabilitiesRequested)
    }

    private func demand(
        panelVisible: Bool,
        sectionExpanded: Bool,
        brightnessEnabled: Bool = true,
        volumeEnabled: Bool = true,
        contrastEnabled: Bool = true,
        capabilitiesEnabled: Bool = true,
        interceptBrightnessKeys: Bool = false,
        hasExternalDisplay: Bool = true,
        needsMaintenance: Bool = false
    ) -> DisplayControlDemand {
        DisplayControlDemandPolicy.resolve(
            panelVisible: panelVisible,
            displaySectionExpanded: sectionExpanded,
            displayModuleVisible: true,
            brightnessControlEnabled: brightnessEnabled,
            volumeControlEnabled: volumeEnabled,
            contrastControlEnabled: contrastEnabled,
            capabilitiesEnabled: capabilitiesEnabled,
            brightnessKeyInterceptionEnabled: interceptBrightnessKeys,
            needsBuiltInBlackoutMaintenance: needsMaintenance,
            hasExternalDisplay: hasExternalDisplay
        )
    }
}
