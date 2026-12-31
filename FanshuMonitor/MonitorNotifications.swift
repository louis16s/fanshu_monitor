import Foundation
import UserNotifications

@MainActor
final class MonitorNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let shared = MonitorNotifications()

    static var center: UNUserNotificationCenter {
        let center = UNUserNotificationCenter.current()
        center.delegate = shared
        return center
    }

    static func text(_ key: String, locale: Locale) -> String {
        Bundle.main.localizedString(forKey: key, value: nil, table: nil, localizations: [locale.language])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
