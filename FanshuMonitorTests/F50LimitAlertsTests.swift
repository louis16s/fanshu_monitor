import Foundation
import Testing
@testable import FanshuMonitor

struct F50LimitAlertsTests {
    @Test func requiresRealCounterAtThresholdAndUsesDevicePeriod() throws {
        let gb: UInt64 = 1 << 30
        let cap = 460 * gb
        var data = F50Readings(today: cap, month: cap - 1, limit: .monthly(cap))
        #expect(F50Readings.formatted(data.month) == F50Readings.formatted(cap))
        #expect(F50LimitEvent(data) == nil)
        data.month = nil
        #expect(F50LimitEvent(data) == nil)
        data.month = cap
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let day1 = Date(timeIntervalSince1970: 0)
        let day2 = day1.addingTimeInterval(86_400)
        let feb = day1.addingTimeInterval(31 * 86_400)
        func id(_ date: Date) -> String? { F50LimitEvent(data, date: date, timeZone: utc)?.id }
        #expect(id(day1) != nil)
        #expect(id(day1) == id(day2))
        #expect(id(day1) != id(feb))
        data.limit = .daily(cap)
        #expect(id(day1) != id(day2))
        data.limit = .unset
        #expect(id(day1) == nil)
        data.limit = .billingCycle(cap, used: cap)
        #expect(id(day1) == nil)
        data = try F50Client.decode(Data(#"{"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"billing_cycle","billing_cycle_data":101,"billing_cycle_start":"2026-12-10"}"#.utf8), for: .limit)
        #expect(id(day1) != nil && id(day1) == id(feb))
    }

    @MainActor @Test func deduplicatesOnlySuccessfulDeliveriesIncludingAcrossRelaunch() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var attempted: [String] = []
        let post: F50LimitAlerts.Post = { event in
            attempted.append(event.id)
            return attempted.count > 1
        }
        let alerts = F50LimitAlerts(defaults: defaults, post: post)
        let data = F50Readings(today: 101, limit: .daily(100))
        let date = Date(timeIntervalSince1970: 1_000_000)
        alerts.observe(data, at: date)
        alerts.cancel()
        await Task.yield()
        #expect(attempted.isEmpty)
        alerts.observe(data, at: date)
        for _ in 0..<100 where attempted.count < 1 { await Task.yield() }
        #expect(attempted.count == 1)
        for _ in 0..<20 { alerts.observe(data, at: date) }
        for _ in 0..<100 where attempted.count < 2 { await Task.yield() }
        #expect(attempted.count == 2)
        let fresh = F50LimitAlerts(defaults: defaults, post: post)
        fresh.observe(data, at: date)
        await Task.yield()
        #expect(attempted.count == 2)
        fresh.observe(data, at: date.addingTimeInterval(86_400))
        for _ in 0..<100 where attempted.count < 3 { await Task.yield() }
        #expect(attempted.count == 3)
        #expect(Set(attempted).count == 2)
    }

    @MainActor @Test func closedPanelChecksOnlyRequiredMonthlyCountersAndStopsOnLoss() async throws {
        actor Source {
            var calls = [F50Client.Endpoint]()
            func read(_ endpoint: F50Client.Endpoint) throws -> F50Readings {
                calls.append(endpoint)
                switch endpoint {
                case .usage:
                    return F50Readings(month: 999)
                case .limit:
                    return try F50Client.decode(Data(#"{"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"monthly","data_check_reference":"default"}"#.utf8), for: .limit)
                case .rates, .monthTotals, .signal, .signalDetails, .ratesWithSignalDetails:
                    return F50Readings(month: calls.count > 3 ? 100 : 80)
                }
            }
        }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var events = [F50LimitEvent]()
        var checks = 0
        let alerts = F50LimitAlerts(defaults: defaults, authorized: {
            checks += 1
            return checks <= 2
        }) { event in events.append(event); return true }
        let source = Source()
        var now = ContinuousClock.now
        let monitor = F50Monitor(alerts: alerts, now: { now }, read: { _, endpoint in try await source.read(endpoint) })
        defer { monitor.stop() }
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<300 where monitor.state == .connecting { await Task.yield() }
        try #require(monitor.state == .connected)
        #expect(monitor.readings.remaining == 20)
        #expect(await monitor.poll() == nil)
        func setAlerts(_ enabled: Bool) {
            monitor.configure(visible: false, metrics: [.download], notify: enabled, header: .hidden)
        }
        now += .seconds(59)
        setAlerts(true)
        for _ in 0..<100 where checks < 1 { await Task.yield() }
        #expect(await monitor.poll() == .seconds(1))
        setAlerts(false)
        #expect(await source.calls == [.usage, .limit, .monthTotals])
        #expect(events.isEmpty)
        now += .seconds(1)
        setAlerts(true)
        for _ in 0..<300 where events.isEmpty { await Task.yield() }
        #expect(events.map(\.used) == [100])
        #expect(await source.calls == [.usage, .limit, .monthTotals, .limit, .monthTotals])
        monitor.refreshNotificationAccess()
        for _ in 0..<100 where checks < 3 { await Task.yield() }
        now += .seconds(61)
        #expect(await monitor.poll() == nil)
        #expect(await source.calls.count == 5)
        monitor.didDetectDevice(false)
        now += .seconds(61)
        #expect(await monitor.poll() == nil)
        #expect(!monitor.isDetected)
        #expect(monitor.state == .signedOut)
        #expect(monitor.readings == F50Readings())
    }

    @MainActor @Test(arguments: [F50HeaderPreference.signal, .hidden])
    func signalHeaderDoesNotSuppressAlertsOrPollSignalWhenClosed(header: F50HeaderPreference) async throws {
        @MainActor final class Source {
            var calls = [F50Client.Endpoint]()
            var bytes: UInt64 = 75
            func read(_ endpoint: F50Client.Endpoint) throws -> F50Readings {
                calls.append(endpoint)
                switch endpoint {
                case .usage: return F50Readings(today: bytes)
                case .limit: return F50Readings(limit: .daily(100))
                case .signal: return try F50Client.decode(Data(#"{"network_type":"5G","rssi":"4"}"#.utf8), for: .signal)
                default: Issue.record("Unexpected speed or detailed radio request"); return F50Readings()
                }
            }
        }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = Source()
        var now = ContinuousClock.now
        var authorized = false
        var sent = [UInt64]()
        let alerts = F50LimitAlerts(defaults: defaults, authorized: { authorized = true; return true }) {
            sent.append($0.used)
            return true
        }
        let monitor = F50Monitor(alerts: alerts, now: { now }, read: { _, endpoint in try await source.read(endpoint) })
        defer { monitor.stop() }
        monitor.configure(visible: true, metrics: [], notify: true, header: header)
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<300 where monitor.readings.signal.bars == nil || !authorized { await Task.yield() }
        try #require(source.calls == [.usage, .limit, .signal])
        #expect(monitor.readings.signal.bars == 4)
        source.bytes = 100
        now += .seconds(59)
        #expect(await monitor.poll() == .seconds(2))
        #expect(sent.isEmpty)
        now += .seconds(1)
        #expect(await monitor.poll() == .seconds(2))
        for _ in 0..<300 where sent.isEmpty { await Task.yield() }
        #expect(sent == [100])
        #expect(source.calls.suffix(4) == [.signal, .limit, .usage, .signal])
        monitor.configure(visible: false, metrics: [], notify: true, header: header)
        for _ in 0..<10 { await Task.yield() }
        now += .seconds(60)
        #expect(await monitor.poll() == .seconds(60))
        #expect(source.calls.suffix(2) == [.limit, .usage])
        #expect(sent == [100])
    }

    @MainActor @Test func freshLoginDoesNotDuplicateCallsOrConvertStaleUsageIntoAnAlert() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        actor Source {
            var calls = [F50Client.Endpoint]()
            func read(_ endpoint: F50Client.Endpoint) -> F50Readings {
                calls.append(endpoint)
                switch endpoint {
                case .usage: return F50Readings(today: 100)
                case .limit: return F50Readings(limit: .daily(100))
                case .rates, .monthTotals, .signal, .signalDetails, .ratesWithSignalDetails: return F50Readings(download: 3)
                }
            }
        }
        let source = Source()
        var attempts = 0
        let alerts = F50LimitAlerts(defaults: defaults, authorized: { true }) { _ in
            attempts += 1
            return false
        }
        let monitor = F50Monitor(alerts: alerts, read: { _, endpoint in await source.read(endpoint) })
        defer { monitor.stop() }
        monitor.configure(visible: false, metrics: [], notify: true)
        monitor.didDetectDevice(true)
        monitor.connect(password: "fixture-only")
        for _ in 0..<300 where attempts == 0 { await Task.yield() }
        #expect(attempts == 1)
        #expect(await source.calls == [.usage, .limit])
        monitor.configure(visible: true, metrics: [.download], notify: true)
        for _ in 0..<300 where monitor.readings.download == nil { await Task.yield() }
        await Task.yield()
        #expect(await source.calls == [.usage, .limit, .rates])
        #expect(attempts == 1)
    }
}
