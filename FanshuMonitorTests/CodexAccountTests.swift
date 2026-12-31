import CFNetwork
import Foundation
import Testing
@testable import FanshuMonitor

struct CodexAccountTests {
    @Test func cliUsesSystemLoopbackHTTPSAndPreservesExclusions() {
        let original = ["NO_PROXY": "intranet", "no_proxy": "intranet,localhost,api.local", "HOME": "/test"]
        let system: [String: Any] = [
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: 10808
        ]
        let env = CodexUsageProxySettings.systemEnvironment(inherited: original, system: system as CFDictionary)
        #expect(env["HTTPS_PROXY"] == "http://127.0.0.1:10808")
        #expect(env["https_proxy"] == env["HTTPS_PROXY"])
        #expect(env["NO_PROXY"] == "localhost,127.0.0.1,::1,intranet,api.local")
        #expect(env["no_proxy"] == env["NO_PROXY"])
        #expect(env["HOME"] == original["HOME"])
        #expect(original["HTTPS_PROXY"] == nil)
    }

    @Test func cliDoesNotInventAProxyOrOverrideBypassRules() {
        let original = ["HTTPS_PROXY": "http://localhost:3210"]
        for (host, exceptions) in [("proxy.example", []), ("127.0.0.1", ["chatgpt.com"])] {
            let system: [String: Any] = [
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: host,
                kCFNetworkProxiesHTTPSPort as String: 10808,
                kCFNetworkProxiesExceptionsList as String: exceptions
            ]
            let env = CodexUsageProxySettings.systemEnvironment(inherited: original, system: system as CFDictionary)
            #expect(env["HTTPS_PROXY"] == original["HTTPS_PROXY"])
            #expect(env["https_proxy"] == nil)
        }
        let env = CodexUsageProxySettings.systemEnvironment(inherited: [:], system: nil)
        #expect(env["HTTPS_PROXY"] == nil)
        #expect(env["ALL_PROXY"] == nil)
    }

    private func report(_ key: String?, _ five: Double?, _ week: Double?) -> CodexQuotaReport {
        let periods: [CodexQuotaSnapshot] = [("5h", five), ("week", week)].compactMap { id, used in
            guard let used else { return nil }
            return CodexQuotaSnapshot(id: id, label: id, remaining: 100 - used, limit: 100, usedPercent: used)
        }
        return CodexQuotaReport(accountKey: key, periods: periods)
    }

    @Test func recoveryIsPerAccountAndWindowAcrossRestarts() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func record(_ key: String?, _ five: Double?, _ week: Double?) -> [String] {
            CodexRecoveryTracker.observe(report(key, five, week), defaults: defaults)
        }
        #expect(record("a", 0, 0).isEmpty)
        #expect(record("a", 34, 55).isEmpty)
        #expect(record("b", 0, 0).isEmpty)
        #expect(record("b", 10, 30).isEmpty)
        #expect(record("a", 0.01, nil).isEmpty)
        #expect(record("a", nil, nil).isEmpty)
        #expect(record(nil, 0, 0).isEmpty)
        #expect(record("a", 0, nil) == ["5H"])
        #expect(record("a", 0, 0) == ["WEEK"])
        #expect(record("a", 0, 0).isEmpty)
        let relaunched = try #require(UserDefaults(suiteName: suite))
        #expect(CodexRecoveryTracker.observe(report("b", 0, 0), defaults: relaunched) == ["5H", "WEEK"])
        #expect(record("b", 0, 0).isEmpty)
    }

    @Test func accountIdentifiersStayOutOfPanelMetrics() {
        let record = report("0123abcdef123456", 5, 20)
        let current = CodexQuotaSampler.module(from: record)
        let cached = CodexQuotaSampler.fallbackModule(cachedModule: current, errorDescription: "offline")
        for module in [current, cached] {
            #expect(!module.metrics.contains { $0.value == record.accountKey || $0.value == "0123AB" })
        }
    }

    @Test func invalidOrUnrelatedWindowsCannotSignalRecovery() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = CodexRecoveryTracker.observe(report("a", 45, 85), defaults: defaults)
        let limits = try CodexRateLimits.fixture(#"{"rateLimits":{"primary":{"usedPercent":-1,"windowDurationMins":300},"secondary":{"usedPercent":0,"windowDurationMins":43200}}}"#)
        var decoded = try limits.report()
        decoded.accountKey = "a"
        #expect(CodexRecoveryTracker.observe(decoded, defaults: defaults).isEmpty)
        #expect(CodexRecoveryTracker.observe(report("a", 0, 0), defaults: defaults) == ["5H", "WEEK"])
    }

    @MainActor @Test func remindersRespectVisibilityAndReset() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = MonitorSettings(defaults: defaults)
        #expect(!settings.codexRecoveryAlertsEnabled)
        settings.codexRecoveryAlertsEnabled = true
        #expect(MonitorSettings(defaults: defaults).codexRecoveryAlertsEnabled)
        _ = CodexRecoveryTracker.observe(report("a", 50, 60), defaults: defaults)
        #expect(MonitorSamplingPolicy.activeKinds(visibleKinds: [.codex], panelVisible: false, ringSource: .cpu, codexAlerts: true) == [.codex])
        #expect(MonitorSamplingPolicy.activeKinds(visibleKinds: [], panelVisible: false, ringSource: .cpu, codexAlerts: true).isEmpty)
        settings.resetAll()
        #expect(!settings.codexRecoveryAlertsEnabled)
        #expect(defaults.object(forKey: CodexRecoveryTracker.storageKey) == nil)
    }

    @Test func replacingLoginNeverReusesPreviousPlanOnFailure() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data("opaque marker".utf8)
        try data.write(to: file)
        let original = CodexHome.revision(at: file)
        let client = CodexUsageClient(loginMarkerURL: file, transport: {
            guard CodexHome.revision(at: file) == original else { throw URLError(.timedOut) }
            return try .fixture(#"{"accountId":"a","rateLimits":{"planType":"plus","primary":{"usedPercent":42}}}"#)
        })
        let sampler = CodexQuotaSampler(client: client, saveReport: { _ in })
        let first = await sampler.sample(previous: nil)
        #expect(first.summary == "Plus")
        try data.write(to: file, options: .atomic)
        let next = await sampler.sample(previous: first)
        #expect(next.summary == "--")
        #expect(next.samples.isEmpty)
        #expect(next.context != first.context)
        #expect(next.metrics.first { $0.name == "five-hour" }?.value == "--")
    }

    @Test func logoutClearsOnlyTheMatchingSnapshot() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var current = report("current", 10, 40)
        current.loginRevision = "active"
        CodexQuotaCache.save(current, defaults: defaults)
        CodexQuotaCache.invalidate(matching: "previous", defaults: defaults)
        #expect(CodexQuotaCache.loadModule(defaults: defaults, revision: "active") != nil)
        CodexQuotaCache.invalidate(matching: "active", defaults: defaults)
        #expect(CodexQuotaCache.loadModule(defaults: defaults, revision: "active") == nil)
    }

    @MainActor @Test func oldPanelSelectionCannotOverrideCurrentCLIQuota() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID().uuidString
        let generation = UUID().uuidString
        let legacy: [String: Any] = [
            "accounts": [["name": "Prior", "id": id, "generation": generation]],
            "selectedID": id
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "settings.codex.profiles")
        defaults.set(true, forKey: "settings.codex.desktopLink")
        var stale = report("previous", 12, 25)
        stale.planType = "pro"
        stale.loginRevision = "profile:\(id):\(generation)"
        CodexQuotaCache.save(stale, defaults: defaults)
        let settings = MonitorSettings(defaults: defaults)
        settings.setVisible(true, for: .codex)
        let store = MonitorStore(settings: settings)
        let module = try #require(store.modules.first { $0.kind == .codex })
        #expect(module.context?.revision != stale.loginRevision)
        #expect(module.summary != "Pro")
        #expect(!CodexQuotaPresentation(metrics: module.metrics).hasWeeklyQuota)
    }
}
