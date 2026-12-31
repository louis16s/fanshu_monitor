import Foundation
import CFNetwork

nonisolated enum CodexQuotaRefreshSchedule {
    static func nextRefreshDate(resetDates: [Date], now: Date) -> Date? {
        resetDates
            .filter { $0 > now }
            .map(roundUpToNextMinute)
            .min()
    }

    private static func roundUpToNextMinute(_ date: Date) -> Date {
        let minute = floor(date.timeIntervalSince1970 / 60) + 1
        return Date(timeIntervalSince1970: minute * 60)
    }
}

actor CodexQuotaSampler {
    private struct QuotaUsageSnapshot: Equatable, Sendable {
        let remainingByID: [String: Double]

        init(report: CodexQuotaReport) {
            remainingByID = Dictionary(
                report.periods.map { period in
                    (period.id, max(0, min(period.limit, period.remaining)))
                },
                uniquingKeysWith: { _, newValue in newValue }
            )
        }

        init?(module: MonitorModule?) {
            guard let module else { return nil }
            let values = [
                "5h": Self.remainingValue(for: "five-hour", in: module),
                "week": Self.remainingValue(for: "weekly", in: module)
            ].compactMapValues { $0 }
            guard !values.isEmpty else { return nil }
            remainingByID = values
        }

        private static func remainingValue(for metricID: MetricID, in module: MonitorModule) -> Double? {
            guard let value = module.metrics.first(where: { $0.name == metricID })?.value,
                  let remainingPercent = Double(value.replacingOccurrences(of: "%", with: "")),
                  remainingPercent.isFinite
            else {
                return nil
            }
            return max(0, min(100, remainingPercent))
        }

        func hasDecrease(comparedTo previous: Self) -> Bool {
            remainingByID.contains { id, remaining in
                guard let previousRemaining = previous.remainingByID[id] else { return false }
                return remaining < previousRemaining - 0.0001
            }
        }
    }

    private let client: CodexUsageClient
    private let now: @Sendable () -> Date
    private let saveReport: @Sendable (CodexQuotaReport) -> Void
    private let clearCache: @Sendable (String?) -> Void
    private var lastPresentedModule: MonitorModule?
    private var loginRevision: String?
    private var lastObservedDate: Date?
    private var lastSuccessfulRefreshDate: Date?
    private var retryNotBefore: Date?
    private var consecutiveFailures = 0
    private var inFlightRefresh: (id: UUID, task: Task<MonitorModule, Never>)?
    private var nextResetRefreshDate: Date?
    private var lastQuotaSnapshot: QuotaUsageSnapshot?
    private var adaptiveRefreshActive = false
    private var unchangedRefreshCount = 0

    init(
        client: CodexUsageClient = CodexUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init,
        clearCache: @escaping @Sendable (String?) -> Void = { CodexQuotaCache.invalidate(matching: $0) },
        saveReport: @escaping @Sendable (CodexQuotaReport) -> Void = { report in
            guard CodexHome.revision() == report.loginRevision else { return }
            // Disk snapshots are useful only if the next launch can verify them.
            if report.loginRevision != nil { CodexQuotaCache.save(report) }
            Task { @MainActor in
                guard CodexHome.revision() == report.loginRevision else { return }
                CodexRecoveryAlerts.shared.receive(report)
            }
        }
    ) {
        self.client = client
        self.now = now
        self.clearCache = clearCache
        self.saveReport = saveReport
    }

    func refresh(
        previous: MonitorModule?, force: Bool,
        refreshInterval: TimeInterval, adaptiveRefreshInterval: TimeInterval
    ) async -> CodexRefreshResult {
        let module = await sample(
            previous: previous, force: force,
            refreshInterval: refreshInterval, adaptiveRefreshInterval: adaptiveRefreshInterval
        )
        // Capture all deadlines on the sampler actor in one pass, using the
        // same successful sample time that determines cache freshness.
        return CodexRefreshResult(
            module: module,
            lastSuccessfulRefreshDate: lastSuccessfulRefreshDate,
            refreshInterval: effectiveRefreshInterval(
                defaultInterval: refreshInterval, adaptiveInterval: adaptiveRefreshInterval
            ),
            scheduledResetRefreshDate: nextResetRefreshDate,
            scheduledRetryRefreshDate: retryNotBefore
        )
    }

    func sample(
        previous: MonitorModule?,
        force: Bool = false,
        refreshInterval: TimeInterval = 300,
        adaptiveRefreshInterval: TimeInterval = 60
    ) async -> MonitorModule {
        let revision = client.revision
        if revision != loginRevision {
            release()
            loginRevision = revision
        }
        // The panel can still hold the last pre-logout value during a retry.
        // Only use its snapshot to seed a newly created sampler.
        let previous = lastPresentedModule ?? (previous?.context?.revision == revision ? previous : nil)
        let sampleDate = now()
        if let lastObservedDate, sampleDate < lastObservedDate {
            // Deadlines are wall-clock dates. Discard stale reservations after
            // a clock rollback so regular refresh and retry can recover now.
            lastSuccessfulRefreshDate = nil
            retryNotBefore = nil
            nextResetRefreshDate = nil
            consecutiveFailures = 0
        }
        lastObservedDate = sampleDate

        if lastQuotaSnapshot == nil {
            lastQuotaSnapshot = QuotaUsageSnapshot(module: previous)
        }

        // Consume an elapsed one-shot deadline before starting or joining work.
        // A failed reset refresh must use retry backoff, not rearm a past date.
        let resetDue = nextResetRefreshDate.map { $0 <= sampleDate } ?? false
        if resetDue {
            nextResetRefreshDate = nil
        }
        if let inFlightRefresh {
            return await inFlightRefresh.task.value
        }

        if !force, !resetDue, !shouldRefresh(interval: effectiveRefreshInterval(
            defaultInterval: refreshInterval,
            adaptiveInterval: adaptiveRefreshInterval
        )) {
            return previous ?? Self.placeholderModule
        }

        let refreshID = UUID()
        let client = client
        let task = Task { [weak self] in
            let result: Result<CodexQuotaReport, Error>
            do {
                result = .success(try await client.load())
            } catch {
                result = .failure(error)
            }
            return await self?.commit(result, refreshID: refreshID, previous: previous)
                ?? Self.placeholderModule
        }
        inFlightRefresh = (refreshID, task)
        return await task.value
    }

    private func commit(_ result: Result<CodexQuotaReport, Error>, refreshID: UUID, previous: MonitorModule?) -> MonitorModule {
        guard inFlightRefresh?.id == refreshID else { return lastPresentedModule ?? Self.placeholderModule }
        guard loginRevision == client.revision else {
            release()
            return Self.placeholderModule
        }
        var module: MonitorModule
        switch result {
        case .success(var report):
            report.loginRevision = loginRevision
            saveReport(report)
            module = Self.module(from: report)
            // A keychain-backed login may change accounts without a file event.
            let sameAccount = previous?.context == module.context
            if !sameAccount {
                lastQuotaSnapshot = nil
                adaptiveRefreshActive = false
                unchangedRefreshCount = 0
            }
            let history = sameAccount ? previous?.samples ?? [] : []
            module.samples = Array((history + [module.value])
                .suffix(MonitorConstants.sparklineMaxPoints))
            lastSuccessfulRefreshDate = now()
            nextResetRefreshDate = CodexQuotaRefreshSchedule.nextRefreshDate(
                resetDates: report.periods.compactMap(\.resetAt),
                now: now()
            )
            retryNotBefore = nil
            consecutiveFailures = 0
            updateAdaptiveRefreshState(with: QuotaUsageSnapshot(report: report))
        case .failure(let error):
            let signedOut = (error as? CodexUsageError) == .notLoggedIn
            if signedOut {
                clearCache(loginRevision)
                lastSuccessfulRefreshDate = nil
                nextResetRefreshDate = nil
                lastQuotaSnapshot = nil
                adaptiveRefreshActive = false
                unchangedRefreshCount = 0
            }
            let fallback = signedOut ? nil : previous
            module = Self.fallbackModule(cachedModule: fallback, errorDescription: error.localizedDescription)
            module.context = .init(revision: loginRevision, accountKey: fallback?.context?.accountKey)
            consecutiveFailures += 1
            retryNotBefore = now().addingTimeInterval(Self.retryDelay(
                consecutiveFailures: consecutiveFailures
            ))
        }
        lastPresentedModule = module
        inFlightRefresh = nil
        return module
    }

    func scheduledResetRefreshDate() -> Date? {
        nextResetRefreshDate
    }

    func scheduledRetryRefreshDate() -> Date? {
        retryNotBefore
    }

    func release() {
        inFlightRefresh?.task.cancel()
        inFlightRefresh = nil
        lastPresentedModule = nil
        loginRevision = nil
        lastObservedDate = nil
        lastSuccessfulRefreshDate = nil
        retryNotBefore = nil
        consecutiveFailures = 0
        nextResetRefreshDate = nil
        lastQuotaSnapshot = nil
        adaptiveRefreshActive = false
        unchangedRefreshCount = 0
    }

    func effectiveRefreshInterval(
        defaultInterval: TimeInterval,
        adaptiveInterval: TimeInterval
    ) -> TimeInterval {
        Self.normalizedRefreshInterval(adaptiveRefreshActive ? adaptiveInterval : defaultInterval)
    }

    private func shouldRefresh(interval: TimeInterval) -> Bool {
        let currentDate = now()
        if consecutiveFailures > 0 {
            return retryNotBefore.map { currentDate >= $0 } ?? true
        }
        guard let lastSuccessfulRefreshDate else { return true }
        return currentDate.timeIntervalSince(lastSuccessfulRefreshDate) >= min(3600, max(60, interval))
    }

    private func updateAdaptiveRefreshState(with snapshot: QuotaUsageSnapshot) {
        guard let previous = lastQuotaSnapshot else {
            lastQuotaSnapshot = snapshot
            return
        }

        if snapshot.hasDecrease(comparedTo: previous) {
            adaptiveRefreshActive = true
            unchangedRefreshCount = 0
        } else if adaptiveRefreshActive {
            if snapshot == previous {
                unchangedRefreshCount += 1
                if unchangedRefreshCount >= 2 {
                    adaptiveRefreshActive = false
                    unchangedRefreshCount = 0
                }
            } else {
                unchangedRefreshCount = 0
            }
        }
        lastQuotaSnapshot = snapshot
    }

    private static func normalizedRefreshInterval(_ interval: TimeInterval) -> TimeInterval {
        min(3600, max(60, interval))
    }

    private static func retryDelay(consecutiveFailures: Int) -> TimeInterval {
        min(60, 15 * pow(2, Double(max(0, consecutiveFailures - 1))))
    }

    static func fallbackModule(
        cachedModule: MonitorModule?,
        errorDescription: String
    ) -> MonitorModule {
        let cachedPlan = cachedPlanName(in: cachedModule)
        return MonitorModule(
            kind: .codex,
            value: cachedModule?.value ?? 0,
            summary: cachedPlan,
            metrics: [
                MonitorMetric(name: "plan", value: cachedPlan),
                MonitorMetric(name: "five-hour", value: cachedMetric("five-hour", in: cachedModule)),
                MonitorMetric(name: "weekly", value: cachedMetric("weekly", in: cachedModule)),
                MonitorMetric(name: "five-hour-reset", value: cachedMetric("five-hour-reset", in: cachedModule)),
                MonitorMetric(name: "weekly-reset", value: cachedMetric("weekly-reset", in: cachedModule)),
                MonitorMetric(name: "reset-credits", value: cachedMetric("reset-credits", in: cachedModule)),
                MonitorMetric(name: "status", value: errorDescription)
            ],
            samples: cachedModule?.samples ?? []
        )
    }

    private static func cachedMetric(_ name: MetricID, in module: MonitorModule?) -> String {
        module?.metrics.first { $0.name == name }?.value ?? "--"
    }

    private static func cachedPlanName(in module: MonitorModule?) -> String {
        let metricValue = cachedMetric("plan", in: module)
        if isUsablePlanName(metricValue) {
            return metricValue
        }
        if let summary = module?.summary, isUsablePlanName(summary) {
            return summary
        }
        return "--"
    }

    private static func isUsablePlanName(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != "--" && trimmed != "刷新中"
    }

    private static let placeholderModule = MonitorModule(
        kind: .codex,
        value: 0,
        summary: "刷新中",
        metrics: [
            MonitorMetric(name: "plan", value: "--"),
            MonitorMetric(name: "five-hour", value: "--"),
            MonitorMetric(name: "weekly", value: "--"),
            MonitorMetric(name: "five-hour-reset", value: "--"),
            MonitorMetric(name: "weekly-reset", value: "--"),
            MonitorMetric(name: "reset-credits", value: "--")
        ],
        samples: []
    )

    static func module(from report: CodexQuotaReport) -> MonitorModule {
        let fiveHour = report.periods.first { $0.id == "5h" }
        let weekly = report.periods.first { $0.id == "week" }
        let fiveHourRemainingValue = (fiveHour?.remainingRatio ?? weekly?.remainingRatio).map { $0 * 100 } ?? 0
        let fiveHourRemaining = percentText(fiveHour?.remainingRatio)
        let weeklyRemaining = percentText(weekly?.remainingRatio)
        let fiveHourResetText = formattedFiveHourReset(fiveHour?.resetAt)
        let weeklyResetText = formattedWeeklyReset(weekly?.resetAt)
        let planName = normalizedPlanName(report.planType)

        return MonitorModule(
            kind: .codex,
            context: .init(revision: report.loginRevision, accountKey: report.accountKey),
            value: fiveHourRemainingValue,
            summary: planName,
            metrics: [
                MonitorMetric(name: "plan", value: planName),
                MonitorMetric(name: "five-hour", value: fiveHourRemaining),
                MonitorMetric(name: "weekly", value: weeklyRemaining),
                MonitorMetric(name: "five-hour-reset", value: fiveHourResetText),
                MonitorMetric(name: "weekly-reset", value: weeklyResetText),
                MonitorMetric(name: "reset-credits", value: resetCreditsText(report.resetCredits)),
                MonitorMetric(name: "status", value: report.fetchedAt.map {
                    String(localized: "codex.updated-at") + " " + makeQuotaTimeFormatter().string(from: $0)
                } ?? String(localized: "codex.cached-quota"))
            ],
            samples: []
        )
    }

    private static func percentText(_ ratio: Double?) -> String {
        guard let ratio else { return "--" }
        return "\(Int((ratio * 100).rounded()))%"
    }

    private static func formattedFiveHourReset(_ date: Date?) -> String {
        date.map { makeQuotaTimeFormatter().string(from: $0) } ?? "--"
    }

    private static func formattedWeeklyReset(_ date: Date?) -> String {
        date.map { makeQuotaDateFormatter().string(from: $0) } ?? "--"
    }

    private static func resetCreditsText(_ count: Int?) -> String {
        guard let count else { return "--" }
        return "\(max(0, count)) 张"
    }

    private static func normalizedPlanName(_ planType: String?) -> String {
        guard let planType, !planType.isEmpty else { return "--" }
        switch planType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "free":
            return "Free"
        case "plus":
            return "Plus"
        case "pro":
            return "Pro"
        case "team", "teams", "business":
            return "Team"
        default:
            return planType.prefix(1).uppercased() + planType.dropFirst().lowercased()
        }
    }
}

nonisolated private func makeQuotaTimeFormatter() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.timeZone = .autoupdatingCurrent
    formatter.dateFormat = "MM/dd HH:mm"
    return formatter
}

nonisolated private func makeQuotaDateFormatter() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "M.d"
    return formatter
}

nonisolated struct CodexUsageProxySettings: Sendable {
    let enabled: Bool
    let host: String
    let port: Int
    let type: String

    static func load(defaults: UserDefaults = .standard) -> Self {
        Self(
            enabled: defaults.object(forKey: "settings.codex.localProxy.enabled") as? Bool ?? false,
            host: defaults.string(forKey: "settings.codex.localProxy.host") ?? "127.0.0.1",
            port: defaults.object(forKey: "settings.codex.localProxy.port") as? Int ?? 10808,
            type: defaults.string(forKey: "settings.codex.localProxy.type") ?? "socks5"
        )
    }

    // A menu bar app may not inherit the shell proxy. Honor only an explicit
    // loopback HTTPS route and preserve existing proxy exclusions.
    static func systemEnvironment(
        inherited: [String: String] = ProcessInfo.processInfo.environment,
        system: CFDictionary? = CFNetworkCopySystemProxySettings()?.takeRetainedValue()
    ) -> [String: String] {
        var environment = inherited
        if let system, let url = URL(string: "https://chatgpt.com/"),
           let entries = CFNetworkCopyProxiesForURL(url as CFURL, system).takeRetainedValue() as? [[String: Any]],
           let first = entries.first,
           let type = first[kCFProxyTypeKey as String] as? String,
           [kCFProxyTypeHTTP as String, kCFProxyTypeHTTPS as String].contains(type),
           let host = first[kCFProxyHostNameKey as String] as? String,
           ["localhost", "127.0.0.1", "::1"].contains(host),
           let port = first[kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(port) {
            let proxy = "http://\(host == "::1" ? "[::1]" : host):\(port)"
            environment["HTTPS_PROXY"] = proxy
            environment["https_proxy"] = proxy
        }
        var bypass = ["localhost", "127.0.0.1", "::1"]
        for key in ["NO_PROXY", "no_proxy"] {
            for entry in (inherited[key] ?? "").split(separator: ",") {
                let value = entry.trimmingCharacters(in: .whitespaces)
                if !value.isEmpty, !bypass.contains(value) { bypass.append(value) }
            }
        }
        environment["NO_PROXY"] = bypass.joined(separator: ",")
        environment["no_proxy"] = environment["NO_PROXY"]
        return environment
    }

    func appServerEnvironment(
        inherited: [String: String] = Self.systemEnvironment()
    ) throws -> [String: String] {
        guard enabled else { return inherited }
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, (1...65535).contains(port), type == "socks5" || type == "http",
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              host.rangeOfCharacter(from: CharacterSet(charactersIn: "@/\\?#%")) == nil else {
            throw CodexUsageError.proxyConnectionFailed
        }
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let scheme = type == "socks5" ? "socks5h" : "http"
        let endpoint = "\(scheme)://\(address):\(port)"
        guard let url = URL(string: endpoint), url.host != nil, url.port == port, url.user == nil else {
            throw CodexUsageError.proxyConnectionFailed
        }
        var result = inherited
        result["HTTPS_PROXY"] = endpoint
        result["https_proxy"] = endpoint
        return result
    }

    var connectionProxyDictionary: [AnyHashable: Any]? {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !normalizedHost.isEmpty, (1...65535).contains(port) else { return nil }

        if type == "socks5" {
            return [
                kCFNetworkProxiesSOCKSEnable as String: 1,
                kCFNetworkProxiesSOCKSProxy as String: normalizedHost,
                kCFNetworkProxiesSOCKSPort as String: port
            ]
        }

        return [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: normalizedHost,
            kCFNetworkProxiesHTTPPort as String: port,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: normalizedHost,
            kCFNetworkProxiesHTTPSPort as String: port
        ]
    }
}

nonisolated enum CodexProxyValidator {
    static func validate(_ settings: CodexUsageProxySettings) async -> Bool {
        guard (try? settings.appServerEnvironment(inherited: [:])) != nil,
              let proxyDictionary = settings.connectionProxyDictionary else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = proxyDictionary
        configuration.timeoutIntervalForRequest = 6
        configuration.timeoutIntervalForResource = 6
        configuration.waitsForConnectivity = false

        guard let url = URL(string: "https://auth.openai.com/") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, response) = try await MonitorHTTP.read(request, session: session, maxLength: 0)
            return (200..<300).contains(response.statusCode) || [401, 403].contains(response.statusCode)
        } catch {
            return false
        }
    }
}

nonisolated struct CodexQuotaReport: Codable, Equatable, Sendable {
    var loginRevision: String? = nil
    var accountKey: String? = nil
    var planType: String?
    var periods: [CodexQuotaSnapshot]
    var resetCredits: Int?
    var fetchedAt: Date? = nil
}

nonisolated struct CodexQuotaSnapshot: Codable, Equatable, Sendable {
    var id: String
    var label: String
    var remaining: Double
    var limit: Double
    var usedPercent: Double
    var resetAt: Date?
    var validForRecovery: Bool? = nil

    var remainingRatio: Double? {
        guard limit > 0 else { return nil }
        return max(0, min(1, remaining / limit))
    }
}

nonisolated enum CodexQuotaCache {
    private static let key = "codex.quota.lastSuccessfulReport"

    static func invalidate(matching revision: String?, defaults: UserDefaults = .standard) {
        guard let revision, load(defaults)?.loginRevision == revision else { return }
        defaults.removeObject(forKey: key)
    }

    private static func load(_ defaults: UserDefaults) -> CodexQuotaReport? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(CodexQuotaReport.self, from: data)
    }

    static func loadModule(defaults: UserDefaults = .standard, revision: String?) -> MonitorModule? {
        guard let revision, let report = load(defaults), report.loginRevision == revision else { return nil }
        return CodexQuotaSampler.module(from: report)
    }

    static func save(_ report: CodexQuotaReport, defaults: UserDefaults = .standard) {
        if let cachedReport = load(defaults),
           cachedReport.loginRevision == report.loginRevision,
           cachedReport.accountKey == report.accountKey,
           cachedReport.planType == report.planType,
           cachedReport.periods == report.periods,
           cachedReport.resetCredits == report.resetCredits,
           cachedReport.fetchedAt.map(Self.minuteBucket)
            == report.fetchedAt.map(Self.minuteBucket) {
            return
        }
        guard let data = try? JSONEncoder().encode(report) else { return }
        defaults.set(data, forKey: key)
    }

    private static func minuteBucket(_ date: Date) -> Int64 {
        Int64(floor(date.timeIntervalSince1970 / 60))
    }
}
