import AppKit
import Foundation
import SwiftUI
import Testing
@testable import FanshuMonitor

struct F50Tests {
    @Test func planUsesMatchingCountersAndNeverUnderflows() throws {
        func limit(_ json: String) throws -> F50Readings.Limit? {
            try F50Client.decode(Data(json.utf8), for: .limit).limit
        }
        var sample = F50Readings(today: 25, month: 80)
        #expect(sample.remaining == nil)
        sample.limit = try limit(#"{"data_flow_max_limit":"100","data_flow_check_daily_or_monthly":"daily"}"#)
        #expect(sample.remaining == 75)
        sample.limit = try limit(#"{"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"monthly","data_flow_limit_enabled":"0"}"#)
        #expect(sample.remaining == 20)
        sample.month = 100
        #expect(sample.remaining == 0)
        sample.month = .max
        #expect(sample.remaining == 0)
        sample.month = nil
        #expect(sample.remaining == nil)
        sample.limit = try limit(#"{"data_flow_max_limit":"0"}"#)
        #expect(sample.limit == .unset)
        #expect(sample.remaining == nil)
        #expect(try limit(#"{"data_flow_max_limit":-1}"#) == .unset)
        #expect(try limit(#"{"data_flow_max_limit":"-1"}"#) == .unset)
        sample.month = 80
        sample.limit = try limit(#"{"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"billing_cycle","billing_cycle_data":"35"}"#)
        #expect(sample.remaining == 65)
        sample.limit = try limit(#"{"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"billing_cycle","billing_cycle_data":null}"#)
        #expect(sample.remaining == nil)
        for invalid in ["{}", #"{"data_flow_max_limit":-2}"#, #"{"data_flow_max_limit":200,"data_flow_check_daily_or_monthly":"custom"}"#] {
            #expect(throws: F50Error.unexpectedResponse) { try limit(invalid) }
        }
    }

    @Test func monthlyCountersRequireBothDirectionsAndCannotOverflow() throws {
        func month(_ json: String) throws -> UInt64? {
            try F50Client.decode(Data(json.utf8), for: .rates).month
        }
        #expect(try month(#"{"realtime_rx_thrpt":"0","monthly_rx_bytes":"300","monthly_tx_bytes":42}"#) == 342)
        #expect(try month(#"{"realtime_rx_thrpt":0,"monthly_rx_bytes":300}"#) == nil)
        #expect(try month(#"{"realtime_rx_thrpt":0,"monthly_rx_bytes":"18446744073709551615","monthly_tx_bytes":1}"#) == nil)
    }

    @Test func acceptsStringsAndNumbersWithoutInventingZeroes() throws {
        let rates = try F50Client.decode(
            Data(#"{"realtime_rx_thrpt":"1048576","realtime_tx_thrpt":0}"#.utf8), for: .rates)
        #expect(F50Readings.formatted(rates.download, rate: true) == "1 MB/s")
        #expect(F50Readings.formatted(rates.upload, rate: true) == "0 B/s")
        let usage = try F50Client.decode(Data(#"{"daily_data":1073741824,"monthly_data":"-1"}"#.utf8), for: .usage)
        #expect(F50Readings.formatted(usage.today) == "1 GB")
        #expect(F50Readings.formatted(usage.month) == "--")
        for invalid in ["{}", "<html>Login</html>", #"{"realtime_tx_thrpt":false}"#, #"{"realtime_rx_thrpt":"--"}"#] {
            #expect(throws: F50Error.unexpectedResponse) {
                try F50Client.decode(Data(invalid.utf8), for: .rates)
            }
        }
    }

    @Test func readOnlyRequestsUseDocumentedSigningAndFixedLocalOrigin() throws {
        let client = F50Client(password: "fixture-only")
        let request = try client.request(.rates)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.host == "192.168.0.1")
        #expect(request.url?.port == 2333)
        #expect(request.url?.query?.contains("realtime_rx_thrpt,realtime_tx_thrpt") == true)
        #expect(request.url?.query?.contains("fixture-only") == false)
        #expect(request.value(forHTTPHeaderField: "authorization")?.count == 64)
        let monthly = try client.request(.monthTotals)
        let url = try #require(monthly.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(monthly.httpMethod == "GET")
        #expect(query?.first { $0.name == "cmd" }?.value == "monthly_rx_bytes,monthly_tx_bytes")
        #expect(url.path == request.url?.path)
        #expect(try F50Client.decode(Data(#"{"monthly_rx_bytes":"30","monthly_tx_bytes":15}"#.utf8), for: .monthTotals).month == 45)
        #expect(throws: F50Error.unexpectedResponse) {
            try F50Client.decode(Data(#"{"monthly_tx_bytes":15}"#.utf8), for: .monthTotals)
        }
        let plan = try client.request(.limit)
        #expect(plan.httpMethod == "GET")
        #expect(plan.url?.absoluteString == "http://192.168.0.1:2333/api/get_data_limit")
        #expect(plan.value(forHTTPHeaderField: "kano-sign")?.count == 64)
        #expect(F50Client.signature(.usage, millis: "1718438543772")
                == "d772284e6a11fd4eb4b66ccd06cbbc99c34b07a952c8eb7f71964f7ce1d10ff8")
    }

    @MainActor @Test func disabledModuleHasNoResidentMonitor() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MonitorSettings(defaults: defaults)
        let store = MonitorStore(settings: settings)
        #expect(store.f50 == nil)
        settings.f50Enabled = true
        let hasMonitor = { [weak monitor = store.f50] in monitor != nil }
        #expect(store.f50?.state == .signedOut)
        #expect(hasMonitor())
        #expect(MonitorSettings(defaults: defaults).f50Enabled)
        #expect(settings.f50Metrics == F50Metric.defaults)
        #expect(settings.f50HeaderPreference == .remaining)
        settings.f50HeaderPreference = .signal
        settings.f50Metrics = [.signalBars, .cap, .sessionTime]
        settings.f50LimitAlertsEnabled = false
        settings.f50Enabled = false
        #expect(store.f50 == nil)
        #expect(!hasMonitor())
        let restored = MonitorSettings(defaults: defaults)
        #expect(!restored.f50Enabled)
        #expect(!restored.f50LimitAlertsEnabled)
        #expect(restored.f50HeaderPreference == .signal)
        #expect(restored.f50Metrics == [.signalBars, .cap, .sessionTime])
        restored.f50Metrics = []
        #expect(MonitorSettings(defaults: defaults).f50Metrics.isEmpty)
        for choice in F50HeaderPreference.allCases {
            restored.f50HeaderPreference = choice
            #expect(MonitorSettings(defaults: defaults).f50HeaderPreference == choice)
        }
        restored.resetAll()
        #expect(MonitorSettings(defaults: defaults).f50HeaderPreference == .remaining)
    }

    @MainActor @Test func signalSamplingFollowsHeaderAndExpandedSelections() async throws {
        @MainActor final class Recorder {
            var calls = [F50Client.Endpoint]()
            func read(_ endpoint: F50Client.Endpoint) throws -> F50Readings {
                calls.append(endpoint)
                switch endpoint {
                case .usage: return F50Readings(today: 7)
                case .limit: return F50Readings(limit: .monthly(100))
                case .monthTotals: return F50Readings(month: 40)
                case .signal, .signalDetails, .rates, .ratesWithSignalDetails:
                    return try F50Client.decode(
                        Data(#"{"network_type":"5G","network_signalbar":4,"Z5g_rsrp":-87,"Nr_snr":11,"realtime_rx_thrpt":25,"monthly_rx_bytes":42,"monthly_tx_bytes":1}"#.utf8),
                        for: endpoint
                    )
                }
            }
        }
        let source = Recorder()
        var clock = ContinuousClock.now
        let monitor = F50Monitor(now: { clock }, read: { _, endpoint in try await source.read(endpoint) })
        defer { monitor.stop() }
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<200 where monitor.state == .connecting { await Task.yield() }
        try #require(monitor.readings.remaining == 60)
        source.calls.removeAll()
        clock += .seconds(35)
        monitor.configure(visible: true, metrics: [], notify: false, header: .signal)
        for _ in 0..<200 where monitor.readings.signal.rsrp5G == nil { await Task.yield() }
        #expect(source.calls == [.signal])
        #expect(monitor.readings.remaining == 60 && monitor.readings.download == nil)
        monitor.configure(visible: true, metrics: [.snr5G], notify: false, header: .signal)
        for _ in 0..<200 where source.calls.count < 2 { await Task.yield() }
        #expect(source.calls == [.signal, .signalDetails])
        monitor.configure(visible: true, metrics: [.snr5G, .download, .month], notify: false, header: .signal)
        for _ in 0..<200 where monitor.readings.download == nil { await Task.yield() }
        #expect(source.calls == [.signal, .signalDetails, .usage, .limit, .ratesWithSignalDetails])
        #expect(monitor.readings.remaining == 57)
        monitor.configure(visible: false, metrics: [.snr5G], notify: false, header: .signal)
        #expect(await monitor.poll() == nil)
        monitor.configure(visible: true, metrics: [], notify: false, header: .remaining)
        #expect(await monitor.poll() == .seconds(30))
        #expect(source.calls.count == 5)

        clock += .seconds(90)
        monitor.configure(visible: true, metrics: [], notify: false, header: .hidden)
        for _ in 0..<200 where source.calls.count < 6 { await Task.yield() }
        #expect(source.calls.dropFirst(5) == [.signal])
        #expect(monitor.readings.signal.bars == 4)
        monitor.configure(visible: true, metrics: [.snr5G], notify: false, header: .hidden)
        for _ in 0..<200 where source.calls.count < 7 { await Task.yield() }
        #expect(source.calls.dropFirst(5) == [.signal, .signalDetails])
        monitor.configure(visible: false, metrics: [], notify: false, header: .hidden)
        #expect(await monitor.poll() == nil)
    }

    @MainActor @Test func cancelAndDisconnectStopSampling() async throws {
        let monitor = F50Monitor(read: { _, endpoint in
            switch endpoint {
            case .usage: F50Readings(today: 15, month: 600)
            case .limit: F50Readings(limit: .monthly(900))
            case .rates, .monthTotals, .signal, .signalDetails, .ratesWithSignalDetails: F50Readings(download: 123, upload: 0)
            }
        })
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<100 where monitor.state == .connecting { await Task.yield() }
        #expect(monitor.state == .connected)
        #expect(monitor.readings.download == nil)
        monitor.configure(visible: true, metrics: [.download], notify: false)
        for _ in 0..<100 where monitor.readings.download == nil { await Task.yield() }
        monitor.configure(visible: false, metrics: [.download], notify: false)
        #expect(await monitor.poll() == nil)
        #expect(monitor.readings.download == 123)
        #expect(monitor.readings.today == 15)
        #expect(monitor.readings.remaining == 300)
        monitor.didDetectDevice(false)
        #expect(monitor.state == .signedOut)
        #expect(monitor.readings == F50Readings())
        monitor.connect(password: "fixture-only")
        #expect(monitor.state == .signedOut)
        monitor.didDetectDevice(true)
        #expect(monitor.state == .signedOut)
    }

    @MainActor @Test func rejectionDoesNotRetry() async {
        let monitor = F50Monitor(read: { _, _ in throw F50Error.rejected })
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<100 where monitor.state == .connecting { await Task.yield() }
        #expect(monitor.state == .rejected)
        #expect(await monitor.poll() == nil)
        #expect(monitor.readings == F50Readings())
    }

    @MainActor @Test func collapsedRowRefreshesOnDeadlineWithoutSpeedPolling() async throws {
        actor Source {
            var requests = [F50Client.Endpoint]()
            func read(_ endpoint: F50Client.Endpoint) -> F50Readings {
                requests.append(endpoint)
                switch endpoint {
                case .usage: return F50Readings(today: 10, month: UInt64(requests.count * 10))
                case .limit: return F50Readings(limit: .monthly(100))
                case .rates, .monthTotals, .signal, .signalDetails, .ratesWithSignalDetails: return F50Readings(download: 50)
                }
            }
        }
        let source = Source()
        var current = ContinuousClock.now
        let monitor = F50Monitor(now: { current }, read: { _, endpoint in await source.read(endpoint) })
        defer { monitor.disconnect() }
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<100 where monitor.state == .connecting { await Task.yield() }
        try #require(monitor.readings.remaining == 90)
        current += .seconds(29)
        monitor.configure(visible: true, metrics: [], notify: false)
        #expect(await monitor.poll() == .seconds(1))
        monitor.configure(visible: false, metrics: [], notify: false)
        #expect(await source.requests == [.usage, .limit])
        current += .seconds(1)
        monitor.configure(visible: true, metrics: [], notify: false)
        for _ in 0..<100 where monitor.readings.remaining == 90 { await Task.yield() }
        monitor.configure(visible: false, metrics: [], notify: false)
        #expect(monitor.readings.remaining == 70)
        #expect(await source.requests == [.usage, .limit, .usage, .limit])
    }

    @MainActor @Test func optionalPlanFailureKeepsUsageButAccessDenialEndsSession() async {
        for error in [F50Error.unexpectedResponse, .rejected] {
            let monitor = F50Monitor(read: { _, endpoint in
                if endpoint == .limit { throw error }
                return F50Readings(today: 25, month: 70)
            })
            defer { monitor.disconnect() }
            monitor.didDetectDevice(true)
            monitor.isSignInPresented = true
            monitor.connect(password: "fixture-only")
            for _ in 0..<100 where monitor.state == .connecting { await Task.yield() }
            #expect(monitor.readings.remaining == nil)
            if error == .rejected {
                #expect(monitor.state == .rejected)
                #expect(monitor.isSignInPresented)
                #expect(monitor.readings == F50Readings())
            } else {
                #expect(monitor.state == .connected)
                #expect(!monitor.isSignInPresented)
                #expect(monitor.readings.month == 70)
            }
        }
    }

    @MainActor @Test func cancellingLoginCannotPublishLateResults() async {
        let monitor = F50Monitor(read: { _, endpoint in
            try await Task.sleep(for: .seconds(5))
            return F50Readings(today: 1, month: 5, limit: .monthly(80))
        })
        monitor.didDetectDevice(true)
        monitor.isSignInPresented = true
        monitor.connect(password: "")
        #expect(monitor.state == .signedOut)
        monitor.connect(password: "fixture-only")
        #expect(monitor.state == .connecting)
        await Task.yield()
        monitor.disconnect()
        await Task.yield()
        #expect(!monitor.isSignInPresented)
        #expect(monitor.state == .signedOut)
        #expect(monitor.readings == F50Readings())
        #expect(SettingsTab.f50.route == .f50)
    }

    @MainActor @Test func lateSpeedAfterNetworkLossCannotReplaceNewSession() async throws {
        @MainActor final class Fixture {
            var calls = [F50Client.Endpoint]()
            var pending: CheckedContinuation<F50Readings, Never>?
            var staleReturned = false

            func response(_ endpoint: F50Client.Endpoint) async -> F50Readings {
                calls.append(endpoint)
                switch endpoint {
                case .usage: return F50Readings(today: 25)
                case .limit: return F50Readings(limit: .daily(100))
                case .monthTotals: return F50Readings(month: 500)
                case .rates, .signal, .signalDetails, .ratesWithSignalDetails:
                    if pending != nil { return F50Readings(download: 20) }
                    // A slow firmware response that ignores cancellation must still be discarded.
                    let sample = await withCheckedContinuation { pending = $0 }
                    staleReturned = true
                    return sample
                }
            }
        }
        let source = Fixture()
        let monitor = F50Monitor(read: { _, endpoint in await source.response(endpoint) })
        defer {
            monitor.stop()
            source.pending?.resume(returning: F50Readings())
        }
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<1000 where monitor.state == .connecting { await Task.yield() }
        try #require(monitor.state == .connected)
        monitor.configure(visible: true, metrics: [.download], notify: false)
        for _ in 0..<1000 where source.pending == nil { await Task.yield() }
        try #require(source.pending != nil)
        monitor.didDetectDevice(false)
        for _ in 0..<100 {
            monitor.configure(visible: false, metrics: [], notify: false)
            monitor.configure(visible: true, metrics: [.download], notify: false)
        }
        #expect(source.calls == [.usage, .limit, .rates])
        monitor.didDetectDevice(true)
        #expect(monitor.state == .signedOut)
        monitor.connect(password: "fixture-only")
        for _ in 0..<1000 where monitor.readings.download == nil { await Task.yield() }
        try #require(monitor.readings.download == 20)
        for _ in 0..<100 {
            monitor.configure(visible: false, metrics: [], notify: false)
            monitor.configure(visible: true, metrics: [.download], notify: false)
        }
        monitor.configure(visible: false, metrics: [], notify: false)
        source.pending?.resume(returning: F50Readings(download: 999))
        source.pending = nil
        for _ in 0..<1000 where !source.staleReturned { await Task.yield() }
        await Task.yield()
        #expect(source.staleReturned)
        #expect(monitor.readings.download == 20)
        #expect(monitor.readings.remaining == 75)
        #expect(source.calls == [.usage, .limit, .rates, .usage, .limit, .rates])
    }

    @MainActor @Test func signalBarsUseOneStrengthColorAndKeepUnusedBarsDim() throws {
        let hues: [ClosedRange<CGFloat>] = [-12...12, 15...33, 36...56, 70...110, 135...175]
        for scheme in [ColorScheme.light, .dark] {
            let palette = MonitorPalette(colorScheme: scheme)
            for count in 0...5 {
                let renderer = ImageRenderer(content: F50PanelRow.signalBars(UInt64(count), palette: palette))
                renderer.scale = 2
                let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
                try #require(bitmap.pixelsWide == 46 && bitmap.pixelsHigh == 24)
                var activeColor: NSColor?
                for index in 0..<5 {
                    // Sample each capsule on its centerline, two points above the baseline.
                    let color = try #require(bitmap.colorAt(x: 3 + index * 10, y: 20)?.usingColorSpace(.sRGB))
                    if index < count {
                        let hue = color.hueComponent * 360
                        #expect(hues[count - 1].contains(hue > 330 ? hue - 360 : hue))
                        #expect(color.alphaComponent > 0.95)
                        if let activeColor { #expect(activeColor == color) }
                        activeColor = color
                    } else {
                        #expect((0.04...0.2).contains(color.alphaComponent))
                    }
                }
            }
        }
    }

    @MainActor @Test func localizedRemainingHeaderAndExpandedLayout() async throws {
        let gb: UInt64 = 1 << 30
        let monitor = F50Monitor(read: { _, endpoint in
            switch endpoint {
            case .usage: F50Readings(today: gb)
            case .limit: F50Readings(limit: .monthly(200 * gb))
            case .signal, .signalDetails:
                try F50Client.decode(Data(#"{"network_type":"5G NSA","rssi":5,"nr_rsrp":-110.5,"Nr_snr":18.1}"#.utf8), for: endpoint)
            case .rates, .monthTotals, .ratesWithSignalDetails:
                F50Readings(download: gb, upload: gb / 2, month: 75 * gb)
            }
        })
        defer { monitor.disconnect() }
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<100 where monitor.state == .connecting { await Task.yield() }
        try #require(monitor.readings.remaining == 125 * gb)
        let zh = Locale(identifier: "zh-Hans")
        let en = Locale(identifier: "en")
        #expect(F50HeaderPreference.remaining.value(in: monitor.readings, locale: zh) == "剩余流量 125 GB")
        #expect(F50HeaderPreference.remaining.value(in: monitor.readings, locale: en) == "Data left 125 GB")
        #expect(F50HeaderPreference.remaining.value(in: F50Readings(), locale: zh) == "剩余流量 --")
        #expect(F50HeaderPreference.remaining.value(in: F50Readings(limit: .unset), locale: zh) == "剩余流量 未设限")
        monitor.configure(visible: true, metrics: [.snr5G], notify: false, header: .signal)
        for _ in 0..<300 where monitor.readings.signal.bars == nil { await Task.yield() }
        try #require(monitor.readings.signal.bars == 5)
        let width = MonitorConstants.panelWidth - 20
        for locale in [zh, en] {
            for scheme in [ColorScheme.light, .dark] {
                func layout(expanded: Bool, metrics: Set<F50Metric> = F50Metric.defaults,
                            header: F50HeaderPreference = .remaining) -> CGSize {
                    let row = F50PanelRow(
                        monitor: monitor, theme: MonitorPanelTheme(palette: MonitorPalette(colorScheme: scheme)),
                        metrics: metrics, header: header, expanded: expanded, toggle: {}
                    ).environment(\.locale, locale).environment(\.colorScheme, scheme).frame(width: width)
                    let host = NSHostingView(rootView: row)
                    host.layoutSubtreeIfNeeded()
                    return host.fittingSize
                }
                let collapsed = layout(expanded: false)
                let expanded = layout(expanded: true)
                #expect(collapsed.width == width && expanded.width == width)
                #expect((30...36).contains(collapsed.height))
                #expect((44...62).contains(expanded.height - collapsed.height))
                #expect(layout(expanded: true, metrics: []) == collapsed)
                for header in F50HeaderPreference.allCases {
                    #expect(layout(expanded: false, header: header) == collapsed)
                    #expect(layout(expanded: true, metrics: [], header: header).height == collapsed.height)
                }
                #expect(layout(expanded: true, header: .signal) == expanded)
                #expect(layout(expanded: true, header: .hidden) == expanded)
                let all = layout(expanded: true, metrics: Set(F50Metric.allCases))
                #expect(all.width == width && all.height <= collapsed.height + 159)
                #expect(all.height > expanded.height)
            }
        }
        monitor.didDetectDevice(false)
        let absent = F50PanelRow(monitor: monitor, theme: MonitorPanelTheme(palette: MonitorPalette(colorScheme: .light)),
                                 metrics: F50Metric.defaults, expanded: true, toggle: {})
        #expect(NSHostingView(rootView: absent).fittingSize.height == 0)
    }

    @MainActor @Test func menuMeasurementKeepsBothShortListsVisibleAndScrollsOnlyLongLists() async throws {
        let monitor = F50Monitor(read: { _, endpoint in
            endpoint == .limit ? F50Readings(limit: .daily(100)) : F50Readings(today: 25)
        })
        defer { monitor.stop() }
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<1000 where monitor.state == .connecting { await Task.yield() }
        try #require(monitor.state == .connected)
        let width = MonitorConstants.panelWidth - 20
        let theme = MonitorPanelTheme(palette: MonitorPalette(colorScheme: .light))
        let quota = [MonitorMetric(name: .weekly, value: "60%"), MonitorMetric(name: .weeklyReset, value: "12.31")]
        func measure(_ count: Int, metrics: Set<F50Metric>, compact: Bool = false) -> CGFloat {
            let tasks = (0..<count).map {
                CodexTaskProgress(id: String($0), title: "Task \($0)", completedSteps: 0, totalSteps: 1, activeStep: nil)
            }
            let view = GlassEffectContainer(spacing: 8) {
                PanelDetailList(maximumHeight: compact ? 300 : 720, scrollIdentifier: "panel.modules") {
                    VStack(spacing: 7) {
                        MetricGlassRow(module: .placeholder(kind: .codex), theme: theme, detail: "Plus", details: quota,
                                       codexQuota: CodexQuotaPresentation(metrics: quota), codexTasks: tasks, isExpanded: true)
                        F50PanelRow(monitor: monitor, theme: theme, metrics: metrics, expanded: true, toggle: {})
                    }
                }
                .frame(width: width)
            }
            let host = NSHostingController(rootView: view)
            let ideal = host.view.fittingSize.height
            for proposal in [CGFloat(1), ideal - 20, ideal + 200] {
                let size = host.sizeThatFits(in: CGSize(width: width, height: proposal))
                #expect(abs(size.height - ideal) <= 1)
            }
            host.view.setFrameSize(CGSize(width: width, height: ideal))
            host.view.layoutSubtreeIfNeeded()
            func scrollers(_ view: NSView) -> Int {
                view.subviews.reduce(view is NSScrollView ? 1 : 0) { $0 + scrollers($1) }
            }
            let expected = (count > 12 ? 1 : 0) + (metrics.count > 16 ? 1 : 0) + (compact ? 1 : 0)
            #expect(scrollers(host.view) == expected)
            return ideal
        }
        let base = measure(0, metrics: [])
        let normal = measure(1, metrics: F50Metric.defaults)
        let all = measure(32, metrics: Set(F50Metric.allCases))
        #expect(normal >= base + 60)
        #expect(all >= base + 340 && all < base + 370)
        #expect(measure(32, metrics: Set(F50Metric.allCases), compact: true) == 300)
    }
}
