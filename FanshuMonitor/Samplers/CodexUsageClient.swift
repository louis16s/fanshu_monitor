import CryptoKit
import Foundation

nonisolated enum CodexUsageError: LocalizedError, Equatable {
    case unavailable, notLoggedIn, networkTimedOut, proxyConnectionFailed, serverFailed, invalidPayload

    var errorDescription: String? {
        switch self {
        case .unavailable: "未找到 Codex CLI"
        case .notLoggedIn: "请先登录 Codex CLI"
        case .networkTimedOut: "连接超时"
        case .proxyConnectionFailed: "代理连接失败"
        case .serverFailed: "Codex 额度读取失败"
        case .invalidPayload: "额度数据无法解析"
        }
    }
}

nonisolated struct CodexUsageClient: Sendable {
    typealias Transport = @Sendable () async throws -> CodexRateLimits
    static let requestTimeout: TimeInterval = 12

    private let loginMarkerURL: URL
    var revision: String? { CodexHome.revision(at: loginMarkerURL) }
    private let transport: Transport
    private let now: @Sendable () -> Date

    init(
        loginMarkerURL: URL = CodexHome.loginFile,
        transport: Transport? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.loginMarkerURL = loginMarkerURL
        self.transport = transport ?? { try await CodexAppServer.readQuota() }
        self.now = now
    }

    func load() async throws -> CodexQuotaReport {
        let result = try await transport()
        return try result.report(now: now())
    }
}

// Decode only quota fields from account/rateLimits/read. Other buckets can have
// independent limits and must not replace the general Codex allowance.
nonisolated struct CodexRateLimits: Decodable, Sendable {
    private struct Buckets: Decodable {
        let codex: Bucket?
    }

    private struct Bucket: Decodable {
        let limitId: String?
        let planType: String?
        let primary: Window?
        let secondary: Window?
    }

    private struct Credits: Decodable {
        let availableCount: Int?
    }

    private struct Window: Decodable {
        let usedPercent: Double
        let windowDurationMins: Int?
        let resetsAt: Double?

        func snapshot(defaultID: String) -> CodexQuotaSnapshot? {
            let id: String
            switch windowDurationMins {
            case 300: id = "5h"
            case 10_080: id = "week"
            case nil: id = defaultID
            default: return nil
            }
            let used = min(100, max(0, usedPercent))
            return CodexQuotaSnapshot(
                id: id, label: id == "5h" ? "5H" : "WEEK",
                remaining: 100 - used, limit: 100, usedPercent: used,
                resetAt: resetsAt.flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                validForRecovery: windowDurationMins != nil && (0...100).contains(usedPercent)
            )
        }
    }

    private let rateLimitsByLimitId: Buckets?
    private let rateLimits: Bucket?
    private let rateLimitResetCredits: Credits?
    var accountId: String?
    var fallbackPlan: String? = nil

    private enum CodingKeys: String, CodingKey {
        case rateLimitsByLimitId, rateLimits, rateLimitResetCredits, accountId
    }

    private var selected: Bucket? {
        if let codex = rateLimitsByLimitId?.codex { return codex }
        guard rateLimits?.limitId == nil || rateLimits?.limitId == "codex" else { return nil }
        return rateLimits
    }

    var needsAccount: Bool {
        accountId?.isEmpty != false || selected?.planType == nil
    }

    func report(now: Date = Date()) throws -> CodexQuotaReport {
        guard let bucket = selected else { throw CodexUsageError.invalidPayload }
        let values = [
            bucket.primary?.snapshot(defaultID: "5h"),
            bucket.secondary?.snapshot(defaultID: "week")
        ].compactMap { $0 }
        guard !values.isEmpty, Set(values.map(\.id)).count == values.count else {
            throw CodexUsageError.invalidPayload
        }
        return CodexQuotaReport(
            accountKey: Self.accountKey(accountId), planType: bucket.planType ?? fallbackPlan,
            periods: values.sorted { $0.id < $1.id },
            resetCredits: rateLimitResetCredits?.availableCount, fetchedAt: now
        )
    }

    static func accountKey(_ id: String?) -> String? {
        guard let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return SHA256.hash(data: Data(id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
