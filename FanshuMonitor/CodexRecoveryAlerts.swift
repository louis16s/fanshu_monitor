import Foundation
import OSLog
import UserNotifications

// A window is armed only by a successful, non-full observation. A missing
// window is not evidence that usage has reset.
nonisolated enum CodexRecoveryTracker {
    static let storageKey = "codex.recovery.armedWindows"

    static func observe(_ report: CodexQuotaReport, defaults: UserDefaults) -> [String] {
        guard let account = report.accountKey, !account.isEmpty else { return [] }
        var records = defaults.dictionary(forKey: storageKey) as? [String: Int] ?? [:]
        let previous = records[account] ?? 0
        var armed = previous
        var recovered: [String] = []
        for (id, label, mask) in [("5h", "5H", 1), ("week", "WEEK", 2)] {
            guard let window = report.periods.first(where: { $0.id == id }),
                  window.validForRecovery != false, window.limit > 0,
                  (0...100).contains(window.usedPercent) else { continue }
            if window.usedPercent > 0 {
                armed |= mask
            } else if armed & mask != 0, window.remaining == window.limit {
                armed &= ~mask
                recovered.append(label)
            }
        }
        if armed != previous {
            records[account] = armed == 0 ? nil : armed
            defaults.set(records, forKey: storageKey)
        }
        return recovered
    }
}

@MainActor
final class CodexRecoveryAlerts {
    static let shared = CodexRecoveryAlerts()

    func receive(_ report: CodexQuotaReport) {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Keys.codexRecoveryAlertsEnabled) else { return }
        let recovered = CodexRecoveryTracker.observe(report, defaults: defaults)
        guard !recovered.isEmpty else { return }
        let center = MonitorNotifications.center
        let content = UNMutableNotificationContent()
        content.title = "Codex"
        content.body = String(format: String(localized: "codex.recovery.message"), recovered.joined(separator: " + "))
        content.sound = .default
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
            if let error {
                AppLogger.codex.error("Unable to post quota reminder: \((error as NSError).code)")
            }
        }
    }
}
