import Foundation
import OSLog
import UserNotifications

nonisolated struct F50LimitEvent: Equatable, Sendable {
    let id: String
    let cap: UInt64
    let used: UInt64

    init?(_ sample: F50Readings, date: Date = Date(), timeZone: TimeZone = .current) {
        guard let cap = sample.cap, cap > 0, let used = sample.used, used >= cap else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
        let period: String
        switch sample.limit {
        case .daily: period = "day-\(year)-\(month)-\(day)"
        case .monthly: period = "month-\(year)-\(month)"
        case .billingCycle:
            guard let start = sample.cycleStart, !start.isEmpty else { return nil }
            period = "bill-\(start)"
        case .unset, nil: return nil
        }
        id = "f50-\(period)-\(cap)"
        self.cap = cap
        self.used = used
    }
}

@MainActor
final class F50LimitAlerts {
    typealias Post = @MainActor (F50LimitEvent) async throws -> Bool
    typealias Authorization = @MainActor () async -> Bool
    private static let key = "f50.lastLimitNotification"
    private let defaults: UserDefaults
    private let post: Post
    let authorized: Authorization
    private var pending: Task<Void, Never>?

    init(defaults: UserDefaults, authorized: @escaping Authorization = F50LimitAlerts.hasPermission,
         post: @escaping Post = F50LimitAlerts.deliver) {
        self.defaults = defaults
        self.authorized = authorized
        self.post = post
    }

    func observe(_ sample: F50Readings, at date: Date = .now) {
        guard let event = F50LimitEvent(sample, date: date), pending == nil,
              defaults.string(forKey: Self.key) != event.id else { return }
        pending = Task { [weak self, post, defaults] in
            defer { if !Task.isCancelled { self?.pending = nil } }
            do {
                guard !Task.isCancelled, try await post(event) else { return }
                defaults.set(event.id, forKey: Self.key)
            } catch {
                if !Task.isCancelled {
                    AppLogger.settings.error("F50 notification failed: \((error as NSError).code)")
                }
            }
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }

    private static func hasPermission() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }

    private static func deliver(_ event: F50LimitEvent) async throws -> Bool {
        guard await hasPermission(), !Task.isCancelled else { return false }
        let content = UNMutableNotificationContent()
        let preference = UserDefaults.standard.string(forKey: Keys.languagePreference)
            .flatMap(AppLanguagePreference.init(rawValue:))
        let locale = preference?.locale ?? .current
        content.title = MonitorNotifications.text("f50.limitReached", locale: locale)
        content.body = String(format: MonitorNotifications.text("f50.limitBody", locale: locale), F50Readings.formatted(event.used),
                              F50Readings.formatted(event.cap))
        content.sound = .default
        try await MonitorNotifications.center.add(UNNotificationRequest(identifier: event.id, content: content, trigger: nil))
        return true
    }

    deinit { pending?.cancel() }
}
