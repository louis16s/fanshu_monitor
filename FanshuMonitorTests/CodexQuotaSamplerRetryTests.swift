import Foundation
import CFNetwork
import Testing
@testable import FanshuMonitor

extension CodexRateLimits {
    static func fixture(_ json: String) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }
}

struct CodexQuotaSamplerRetryTests {
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aDelayedResponseCannotCrossAnAccountChange(loadNewFirst: Bool) async throws {
        let auth = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: auth) }
        try Data("old".utf8).write(to: auth)
        let initialRevision = CodexHome.revision(at: auth)
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let saves = CodexRetryCounter()
        let client = CodexUsageClient(loginMarkerURL: auth, transport: {
            if CodexHome.revision(at: auth) == initialRevision {
                started.continuation.finish()
                for await _ in resume.stream {}
                return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":0,"windowDurationMins":300}}}"#)
            }
            return try .fixture(#"{"accountId":"new","rateLimits":{"planType":"pro","primary":{"usedPercent":40,"windowDurationMins":300}}}"#)
        })
        let sampler = CodexQuotaSampler(client: client, saveReport: { _ in _ = saves.increment() })
        async let old = sampler.sample(previous: nil)
        for await _ in started.stream {}
        try Data("new".utf8).write(to: auth, options: .atomic)
        if loadNewFirst {
            _ = await sampler.sample(previous: nil)
        }
        resume.continuation.finish()
        let stale = await old
        #expect(stale.summary != "Plus")
        let latest = await sampler.sample(previous: stale)
        #expect(latest.summary == "Pro")
        #expect(latest.samples == [60])
        #expect(latest.context?.revision == CodexHome.revision(at: auth))
        #expect(saves.value == 1)
    }

    @Test(.timeLimit(.minutes(1))) func releasedRequestCannotOverwriteNewQuota() async throws {
        let started = AsyncStream<Void>.makeStream()
        let calls = CodexRetryCounter()
        let saves = CodexRetryCounter()
        let client = CodexUsageClient(transport: {
            if calls.increment() == 1 {
                started.continuation.finish()
                // Simulate a transport that still delivers a response after cancellation.
                try? await Task.sleep(for: .seconds(10))
                return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":90,"windowDurationMins":300}}}"#)
            }
            return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300}}}"#)
        })
        let sampler = CodexQuotaSampler(client: client, saveReport: { _ in _ = saves.increment() })
        async let old = sampler.sample(previous: nil)
        for await _ in started.stream {}
        await sampler.release()
        _ = await old
        #expect(saves.value == 0)
        let current = await sampler.sample(previous: nil)
        #expect(current.samples == [80])
        #expect(saves.value == 1)
    }

    @Test func historyCountsCommittedSuccessfulRequestsRatherThanReads() async throws {
        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let client = CodexUsageClient(transport: {
            let number = counter.increment()
            if number == 1 { try await Task.sleep(for: .milliseconds(50)) }
            if number > 2 { throw CodexUsageError.networkTimedOut }
            return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300}}}"#)
        })
        let sampler = CodexQuotaSampler(client: client, now: clock.now, saveReport: { _ in })
        let initial = MonitorModule.placeholder(kind: .codex)
        async let first = sampler.sample(previous: initial)
        async let joined = sampler.sample(previous: initial)
        let (firstResult, joinedResult) = await (first, joined)
        #expect(counter.value == 1)
        #expect(firstResult.samples == [80])
        #expect(joinedResult.samples == firstResult.samples)

        var displayed = firstResult
        for _ in 0..<10 {
            displayed = await sampler.sample(previous: displayed)
            #expect(displayed.samples == [80])
        }
        #expect(counter.value == 1)

        let second = await sampler.sample(previous: initial, force: true)
        #expect(counter.value == 2)
        #expect(second.samples == [80, 80])
        let failed = await sampler.sample(previous: second, force: true)
        #expect(counter.value == 3)
        #expect(failed.samples == second.samples)
        let backedOff = await sampler.sample(previous: failed)
        #expect(backedOff.samples == second.samples)
        #expect(counter.value == 3)
    }

    @Test func proxyConfigurationMapsDisabledSocksAndHTTPModes() {
        let disabled = CodexUsageProxySettings(
            enabled: false,
            host: "127.0.0.1",
            port: 10808,
            type: "socks5"
        )
        #expect(disabled.connectionProxyDictionary == nil)

        let socks = CodexUsageProxySettings(
            enabled: true,
            host: "  127.0.0.1  ",
            port: 10808,
            type: "socks5"
        ).connectionProxyDictionary
        #expect(socks?[kCFNetworkProxiesSOCKSEnable as String] as? Int == 1)
        #expect(socks?[kCFNetworkProxiesSOCKSProxy as String] as? String == "127.0.0.1")
        #expect(socks?[kCFNetworkProxiesSOCKSPort as String] as? Int == 10808)

        let http = CodexUsageProxySettings(
            enabled: true,
            host: "proxy.local",
            port: 8080,
            type: "http"
        ).connectionProxyDictionary
        #expect(http?[kCFNetworkProxiesHTTPEnable as String] as? Int == 1)
        #expect(http?[kCFNetworkProxiesHTTPProxy as String] as? String == "proxy.local")
        #expect(http?[kCFNetworkProxiesHTTPPort as String] as? Int == 8080)
        #expect(http?[kCFNetworkProxiesHTTPSEnable as String] as? Int == 1)
        #expect(http?[kCFNetworkProxiesHTTPSProxy as String] as? String == "proxy.local")
        #expect(http?[kCFNetworkProxiesHTTPSPort as String] as? Int == 8080)
    }

    @Test @MainActor func responseLatencyCannotSkipEveryOtherBackgroundRefresh() async throws {
        let clock = CodexRetryClock()
        let calls = CodexRetryCounter()
        let client = CodexUsageClient(transport: {
            _ = calls.increment()
            clock.advance(by: 2)
            return try .fixture(#"{"accountId":"a","rateLimits":{"primary":{"usedPercent":13,"windowDurationMins":10080}}}"#)
        }, now: clock.now)
        let sampler = CodexQuotaSampler(client: client, now: clock.now, saveReport: { _ in })
        let coordinator = SamplingCoordinator { sampler }
        let schedule = MonitorRefreshSchedule()
        let start = clock.now()
        schedule.markRefreshed([.codex], at: start)
        let initial = try #require(await coordinator.refreshCodex(previous: nil, force: true))
        schedule.applyCodexRefresh(initial)
        #expect(initial.lastSuccessfulRefreshDate == start.addingTimeInterval(2))
        for elapsed in stride(from: 5, through: 305, by: 5) {
            clock.set(start.addingTimeInterval(Double(elapsed)))
            if elapsed == 60 {
                let cached = try #require(await coordinator.refreshCodex(previous: initial.module, force: false))
                #expect(cached.lastSuccessfulRefreshDate == initial.lastSuccessfulRefreshDate)
                schedule.applyCodexRefresh(cached)
            }
            let due = schedule.dueKinds(at: clock.now(), visibleKinds: [.codex], panelVisible: false)
            if due.contains(.codex) {
                #expect(elapsed == 305)
                _ = await coordinator.refreshCodex(previous: initial.module, force: false)
            }
        }
        #expect(calls.value == 2)
    }

    @Test func coordinatorReturnsIndependentRetryDeadline() async throws {
        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let client = CodexUsageClient(transport: {
            if counter.increment() <= 3 { throw CodexUsageError.networkTimedOut }
            return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300}}}"#)
        })
        let sampler = CodexQuotaSampler(client: client, now: clock.now, saveReport: { _ in })
        let coordinator = SamplingCoordinator { sampler }
        for delay in [15.0, 30.0, 60.0] {
            let result = try #require(await coordinator.refreshCodex(previous: nil, force: false, refreshInterval: 600))
            #expect(result.refreshInterval == 600)
            #expect(result.scheduledRetryRefreshDate == clock.now().addingTimeInterval(delay))
            _ = await coordinator.refreshCodex(previous: result.module, force: false, refreshInterval: 600)
            clock.advance(by: delay)
        }
        #expect(counter.value == 3)
        let recovered = try #require(await coordinator.refreshCodex(previous: nil, force: false, refreshInterval: 600))
        #expect(recovered.scheduledRetryRefreshDate == nil)
        #expect(recovered.refreshInterval == 600)
        await sampler.release()
        #expect(await sampler.scheduledRetryRefreshDate() == nil)
    }

    @Test(arguments: [false, true])
    func failedResetUsesExistingBackoff(force: Bool) async throws {
        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let savedReports = CodexRetryCounter()
        let realCacheBefore = UserDefaults.standard.data(forKey: "codex.quota.lastSuccessfulReport")
        let client = CodexUsageClient(transport: {
            if counter.increment() > 1 { throw CodexUsageError.networkTimedOut }
            return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300,"resetsAt":1055}}}"#)
        })
        let sampler = CodexQuotaSampler(client: client, now: clock.now, saveReport: { _ in
            _ = savedReports.increment()
        })
        let original = await sampler.sample(previous: nil)
        #expect(await sampler.scheduledResetRefreshDate() == Date(timeIntervalSince1970: 1080))
        clock.advance(by: 79)
        _ = await sampler.sample(previous: original)
        #expect(counter.value == 1)
        clock.advance(by: 1)
        let failed = await sampler.sample(previous: original, force: force)
        #expect(counter.value == 2)
        #expect(await sampler.scheduledResetRefreshDate() == nil)
        #expect(failed.value == original.value)
        _ = await sampler.sample(previous: failed)
        #expect(counter.value == 2)
        clock.advance(by: 15.1)
        _ = await sampler.sample(previous: failed)
        #expect(counter.value == 3)
        #expect(savedReports.value == 1)
        #expect(UserDefaults.standard.data(forKey: "codex.quota.lastSuccessfulReport") == realCacheBefore)
    }

    @Test func quotaRemainingIsClampedAndIndependentOfWindowOrder() throws {
        let report = try CodexRateLimits.fixture(#"{"accountId":"new","rateLimits":{"planType":"pro","primary":{"usedPercent":110,"windowDurationMins":10080},"secondary":{"usedPercent":-5,"windowDurationMins":300}}}"#).report()
        let module = CodexQuotaSampler.module(from: report)
        #expect(module.summary == "Pro")
        #expect(module.metrics.first { $0.name == "five-hour" }?.value == "100%")
        #expect(module.metrics.first { $0.name == "weekly" }?.value == "0%")
        #expect(report.periods.first { $0.id == "week" }?.label == "WEEK")
        #expect(report.fetchedAt != nil)
    }

    @Test func codexUsageClientUsesItsInjectedClockForFetchedAt() async throws {
        let expectedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let client = CodexUsageClient(
            transport: {
                return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300}}}"#)
            },
            now: { expectedNow }
        )

        let report = try await client.load()

        #expect(report.fetchedAt == expectedNow)
    }

    @Test func schedulesTheEarlierQuotaResetAtTheNextMinute() {
        let now = Date(timeIntervalSince1970: 1_000)
        let fiveHourReset = Date(timeIntervalSince1970: 1_055)
        let weeklyReset = Date(timeIntervalSince1970: 1_181)

        #expect(
            CodexQuotaRefreshSchedule.nextRefreshDate(
                resetDates: [weeklyReset, fiveHourReset],
                now: now
            ) == Date(timeIntervalSince1970: 1_080)
        )
        #expect(
            CodexQuotaRefreshSchedule.nextRefreshDate(
                resetDates: [Date(timeIntervalSince1970: 999)],
                now: now
            ) == nil
        )
    }

    @Test func failedRefreshRetriesBeforeTheNormalRefreshInterval() async throws {

        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let responseData = #"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300}}}"#
        let client = CodexUsageClient(
            transport: {
                let attempt = counter.increment()
                if attempt == 1 {
                    throw CodexUsageError.networkTimedOut
                }
                return try .fixture(responseData)
            }
        )
        let sampler = CodexQuotaSampler(client: client, now: clock.now, saveReport: { _ in })

        let failure = await sampler.sample(previous: nil)
        #expect(counter.value == 1)
        #expect(failure.metrics.first { $0.name == "status" }?.value == "连接超时")

        _ = await sampler.sample(previous: failure)
        #expect(counter.value == 1)

        clock.advance(by: 15.1)
        let recovered = await sampler.sample(previous: failure)
        #expect(counter.value == 2)
        #expect(recovered.summary == "Plus")

        clock.advance(by: 61)
        _ = await sampler.sample(previous: recovered, refreshInterval: 600)
        #expect(counter.value == 2)

        // A changed interval takes effect on the next request, without a setter task.
        _ = await sampler.sample(previous: recovered, refreshInterval: 60)
        #expect(counter.value == 3)

        _ = await sampler.sample(previous: recovered, force: true, refreshInterval: 600)
        #expect(counter.value == 4)
    }

    @Test func clockRollbackClearsCodexRefreshAndRetryDeadlines() async throws {

        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let client = CodexUsageClient(
            transport: {
                let attempt = counter.increment()
                if attempt == 1 { throw CodexUsageError.networkTimedOut }
                return try .fixture(#"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300}}}"#)
            }
        )
        let sampler = CodexQuotaSampler(client: client, now: clock.now, saveReport: { _ in })

        _ = await sampler.sample(previous: nil)
        #expect(await sampler.scheduledRetryRefreshDate() == clock.now().addingTimeInterval(15))
        clock.set(Date(timeIntervalSince1970: 900))
        let recovered = await sampler.sample(previous: nil, refreshInterval: 600)
        #expect(counter.value == 2)
        #expect(recovered.summary == "Plus")

        // A successful refresh deadline is also invalidated by the same correction.
        clock.set(Date(timeIntervalSince1970: 800))
        _ = await sampler.sample(previous: recovered, refreshInterval: 600)
        #expect(counter.value == 3)
        await sampler.release()
    }

    @Test func quotaDecreaseTemporarilyUsesFastRefreshUntilTwoUnchangedResults() async throws {

        let counter = CodexRetryCounter()
        let responses = [
            #"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":20,"windowDurationMins":300},"secondary":{"usedPercent":10,"windowDurationMins":10080}}}"#,
            #"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":30,"windowDurationMins":300},"secondary":{"usedPercent":10,"windowDurationMins":10080}}}"#,
            #"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":30,"windowDurationMins":300},"secondary":{"usedPercent":10,"windowDurationMins":10080}}}"#,
            #"{"accountId":"test","rateLimits":{"planType":"plus","primary":{"usedPercent":30,"windowDurationMins":300},"secondary":{"usedPercent":10,"windowDurationMins":10080}}}"#
        ]
        let client = CodexUsageClient(
            transport: {
                let index = min(counter.increment() - 1, responses.count - 1)
                return try .fixture(responses[index])
            }
        )
        let sampler = CodexQuotaSampler(client: client, saveReport: { _ in })

        _ = await sampler.sample(previous: nil, force: true, refreshInterval: 300, adaptiveRefreshInterval: 60)
        #expect(await sampler.effectiveRefreshInterval(defaultInterval: 300, adaptiveInterval: 60) == 300)

        _ = await sampler.sample(previous: nil, force: true, refreshInterval: 300, adaptiveRefreshInterval: 60)
        #expect(await sampler.effectiveRefreshInterval(defaultInterval: 300, adaptiveInterval: 60) == 60)

        _ = await sampler.sample(previous: nil, force: true, refreshInterval: 300, adaptiveRefreshInterval: 60)
        #expect(await sampler.effectiveRefreshInterval(defaultInterval: 300, adaptiveInterval: 60) == 60)

        _ = await sampler.sample(previous: nil, force: true, refreshInterval: 300, adaptiveRefreshInterval: 60)
        #expect(await sampler.effectiveRefreshInterval(defaultInterval: 300, adaptiveInterval: 60) == 300)
    }
}

private final class CodexRetryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_000)

    func now() -> Date {
        lock.withLock { date }
    }

    func advance(by interval: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(interval) }
    }

    func set(_ date: Date) {
        lock.withLock { self.date = date }
    }
}

private final class CodexRetryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
