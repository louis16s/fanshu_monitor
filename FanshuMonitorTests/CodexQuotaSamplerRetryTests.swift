import Foundation
import CFNetwork
import Testing
@testable import FanshuMonitor

struct CodexQuotaSamplerRetryTests {
    @Test(.timeLimit(.minutes(1))) func releasedRequestCannotOverwriteNewQuota() async throws {
        let auth = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"tokens":{"access_token":"fake"}}"#.utf8).write(to: auth)
        defer { try? FileManager.default.removeItem(at: auth) }
        let started = AsyncStream<Void>.makeStream()
        let calls = CodexRetryCounter()
        let saves = CodexRetryCounter()
        let client = CodexUsageClient(authFileURL: auth, transport: { request in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if calls.increment() == 1 {
                started.continuation.finish()
                // Simulate a transport that still delivers a response after cancellation.
                try? await Task.sleep(for: .seconds(10))
                return (Data(#"{"rate_limit":{"primary_window":{"used_percent":90}}}"#.utf8), response)
            }
            return (Data(#"{"rate_limit":{"primary_window":{"used_percent":20}}}"#.utf8), response)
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
        let auth = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"tokens":{"access_token":"fake"}}"#.utf8).write(to: auth)
        defer { try? FileManager.default.removeItem(at: auth) }
        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let client = CodexUsageClient(authFileURL: auth, transport: { request in
            let number = counter.increment()
            if number == 1 { try await Task.sleep(for: .milliseconds(50)) }
            if number > 2 { throw URLError(.timedOut) }
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"rate_limit":{"primary_window":{"used_percent":20}}}"#.utf8), response)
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

    @Test func coordinatorReturnsIndependentRetryDeadline() async throws {
        let auth = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"tokens":{"access_token":"fake"}}"#.utf8).write(to: auth)
        defer { try? FileManager.default.removeItem(at: auth) }
        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let client = CodexUsageClient(authFileURL: auth, transport: { request in
            if counter.increment() <= 3 { throw URLError(.timedOut) }
            let response = try #require(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"rate_limit":{"primary_window":{"used_percent":20}}}"#.utf8), response)
        })
        let sampler = CodexQuotaSampler(client: client, now: clock.now, saveReport: { _ in })
        let coordinator = SamplingCoordinator(codexSampler: sampler)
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
    func accountSelectionAndFailedResetUseExistingBackoff(force: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let auth = root.appendingPathComponent("auth.json")
        try Data(#"{"tokens":{"access_token":"test","account_id":"selected-account"}}"#.utf8).write(to: auth)
        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let savedReports = CodexRetryCounter()
        let realCacheBefore = UserDefaults.standard.data(forKey: "codex.quota.lastSuccessfulReport")
        let client = CodexUsageClient(authFileURL: auth, transport: { request in
            #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "selected-account")
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            if counter.increment() > 1 { throw URLError(.timedOut) }
            let response = try #require(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(#"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":20,"reset_at":1055,"limit_window_seconds":18000}}}"#.utf8), response)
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
        let data = Data(#"{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":110,"limit_window_seconds":604800},"secondary_window":{"used_percent":-5,"limit_window_seconds":18000}}}"#.utf8)
        let report = try CodexUsageClient.parseUsage(data)
        let module = CodexQuotaSampler.module(from: report)
        #expect(module.summary == "Pro")
        #expect(module.metrics.first { $0.name == "five-hour" }?.value == "100%")
        #expect(module.metrics.first { $0.name == "weekly" }?.value == "0%")
        #expect(report.periods.first { $0.id == "week" }?.label == "WEEK")
        #expect(report.fetchedAt != nil)
    }

    @Test func codexUsageClientUsesItsInjectedClockForFetchedAt() async throws {
        let auth = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(#"{"tokens":{"access_token":"test"}}"#.utf8).write(to: auth)
        defer { try? FileManager.default.removeItem(at: auth) }
        let expectedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let client = CodexUsageClient(
            authFileURL: auth,
            transport: { request in
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                ))
                return (Data(#"{"plan_type":"plus"}"#.utf8), response)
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
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let authURL = root.appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"tokens":{"access_token":"test-token"}}"#.utf8).write(to: authURL)
        defer { try? FileManager.default.removeItem(at: root) }

        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let responseData = Data(#"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":18000}}}"#.utf8)
        let client = CodexUsageClient(
            authFileURL: authURL,
            usageURL: try #require(URL(string: "https://example.com/usage")),
            transport: { request in
                let attempt = counter.increment()
                if attempt == 1 {
                    throw URLError(.timedOut)
                }
                return (
                    responseData,
                    HTTPURLResponse(
                        url: request.url!,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: nil
                    )!
                )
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
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let authURL = root.appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"tokens":{"access_token":"test-token"}}"#.utf8).write(to: authURL)
        defer { try? FileManager.default.removeItem(at: root) }

        let clock = CodexRetryClock()
        let counter = CodexRetryCounter()
        let client = CodexUsageClient(
            authFileURL: authURL,
            usageURL: try #require(URL(string: "https://example.com/usage")),
            transport: { request in
                let attempt = counter.increment()
                if attempt == 1 { throw URLError(.timedOut) }
                let url = try #require(request.url)
                let response = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                ))
                return (Data(#"{"plan_type":"plus"}"#.utf8), response)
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
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let authURL = root.appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"tokens":{"access_token":"test-token"}}"#.utf8).write(to: authURL)
        defer { try? FileManager.default.removeItem(at: root) }

        let counter = CodexRetryCounter()
        let responses = [
            #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":18000},"secondary_window":{"used_percent":10,"limit_window_seconds":604800}}}"#,
            #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":30,"limit_window_seconds":18000},"secondary_window":{"used_percent":10,"limit_window_seconds":604800}}}"#,
            #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":30,"limit_window_seconds":18000},"secondary_window":{"used_percent":10,"limit_window_seconds":604800}}}"#,
            #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":30,"limit_window_seconds":18000},"secondary_window":{"used_percent":10,"limit_window_seconds":604800}}}"#
        ].map { Data($0.utf8) }
        let client = CodexUsageClient(
            authFileURL: authURL,
            transport: { request in
                let index = min(counter.increment() - 1, responses.count - 1)
                let response = try #require(HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                ))
                return (responses[index], response)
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
