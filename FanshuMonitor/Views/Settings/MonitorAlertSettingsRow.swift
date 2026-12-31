import Combine
import OSLog
import SwiftUI
import UserNotifications

struct MonitorAlertSettingsRow: View {
    @Environment(\.locale) private var locale
    let title: String
    var detail: String? = nil
    let identifier: String
    @Binding var enabled: Bool
    let isActive: () -> Bool
    @State private var denied = false
    @State private var needsPermission = false
    @State private var requesting = false

    var body: some View {
        SettingsRow(
            title: title,
            subtitle: denied ? MonitorNotifications.text("codex.recovery.denied", locale: locale) : detail
        ) {
            if denied {
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.fanshu.monitor") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Image(systemName: "arrow.up.right.square")
                }
                .help(Text("codex.recovery.open"))
                .accessibilityLabel(Text("codex.recovery.open"))
            }
            Toggle(title, isOn: Binding(
                get: { enabled && !needsPermission && !denied },
                set: { requested in
                    guard requested else {
                        enabled = false
                        return
                    }
                    requesting = true
                    Task { @MainActor in
                        defer { requesting = false }
                        let center = UNUserNotificationCenter.current()
                        do {
                            _ = try await center.requestAuthorization(options: [.alert, .sound])
                        } catch {
                            AppLogger.settings.error("Notification authorization request failed: \((error as NSError).code)")
                        }
                        let status = await center.notificationSettings().authorizationStatus
                        denied = status == .denied
                        needsPermission = status == .notDetermined
                        guard isActive() else { return }
                        enabled = status == .authorized || status == .provisional
                    }
                }
            ))
            .accessibilityIdentifier(identifier)
            .toggleStyle(.switch)
            .labelsHidden()
            .disabled(requesting || denied)
        }
        .task { await updateAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await updateAuthorization() }
        }
    }

    private func updateAuthorization() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        denied = status == .denied
        needsPermission = status == .notDetermined
    }
}
