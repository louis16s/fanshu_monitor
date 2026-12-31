import SwiftUI

extension F50Monitor.State {
    var label: LocalizedStringKey {
        switch self {
        case .signedOut: "f50.signIn"
        case .connecting: "f50.connecting"
        case .connected: "f50.connected"
        case .disconnected: "f50.offline"
        case .rejected: "f50.rejected"
        case .incompatible: "f50.incompatible"
        }
    }
}

struct F50SettingsView: View {
    @ObservedObject var settings: MonitorSettings
    let monitor: F50Monitor?
    @Environment(\.locale) private var locale

    var body: some View {
        SettingsPage {
            SettingsGroup("F50") {
                SettingsRow(title: String(localized: "settings.show-in-panel")) {
                    Toggle("", isOn: $settings.f50Enabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel(Text("settings.show-in-panel"))
                        .accessibilityIdentifier("settings.f50.enabled")
                }
                if settings.f50Enabled, let monitor {
                    SettingsDivider()
                    F50CredentialsRow(monitor: monitor)
                    SettingsDivider()
                    SettingsRow(title: String(localized: "settings.header-value", locale: locale)) {
                        Picker("settings.header-value", selection: $settings.f50HeaderPreference) {
                            ForEach(F50HeaderPreference.allCases, id: \.self) { choice in
                                Text(verbatim: choice.title(locale: locale)).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                        .accessibilityIdentifier("settings.f50.header")
                    }
                    SettingsDivider()
                    MonitorAlertSettingsRow(
                        title: MonitorNotifications.text("f50.alertTitle", locale: locale),
                        identifier: "settings.f50.limitAlerts",
                        enabled: $settings.f50LimitAlertsEnabled
                    ) { settings.f50Enabled }
                }
            }
            ForEach(F50Metric.Group.allCases, id: \.self) { group in
                SettingsGroup(group.title(locale: locale)) {
                    LazyVGrid(columns: [.init(.flexible(), alignment: .leading),
                                       .init(.flexible(), alignment: .leading)], spacing: 12) {
                        ForEach(F50Metric.allCases.filter { $0.group == group }, id: \.self) { metric in
                            Toggle(metric.title(locale: locale), isOn: selection(for: metric))
                                .toggleStyle(.checkbox)
                                .accessibilityIdentifier("settings.f50.metric.\(metric.rawValue)")
                        }
                    }
                    .padding(14)
                }
                .disabled(!settings.f50Enabled)
                .opacity(settings.f50Enabled ? 1 : 0.5)
            }
        }
    }

    private func selection(for metric: F50Metric) -> Binding<Bool> {
        Binding(
            get: { settings.f50Metrics.contains(metric) },
            set: { selected in
                if selected { settings.f50Metrics.insert(metric) }
                else { settings.f50Metrics.remove(metric) }
            }
        )
    }
}

private struct F50CredentialsRow: View {
    @ObservedObject var monitor: F50Monitor
    @State private var pendingForget: String?

    var body: some View {
        SettingsRow(title: "UFI-TOOLS") {
            HStack(spacing: 10) {
                if monitor.hasSavedPassword {
                    Button { pendingForget = monitor.savedNetworkID } label: {
                        Image(systemName: "key.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(monitor.state == .connecting || monitor.isForgettingPassword)
                    .help(Text("f50.forget"))
                    .accessibilityLabel(Text("f50.forget"))
                    .accessibilityIdentifier("settings.f50.forget")
                }
                if !monitor.isDetected {
                    Text("f50.notDetected").foregroundStyle(.secondary)
                } else if monitor.state == .connected {
                    Label {
                        Text(monitor.state.label).foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                } else if monitor.state != .signedOut {
                    Text(monitor.state.label).foregroundStyle(.secondary)
                }
                if !monitor.isDetected {
                    Button("f50.retry") { monitor.redetect() }
                        .accessibilityIdentifier("settings.f50.retry")
                } else if monitor.state == .connected || monitor.state == .connecting {
                    Button("f50.disconnect") { monitor.disconnect() }
                        .accessibilityIdentifier("settings.f50.disconnect")
                } else if monitor.canConnectSaved {
                    Button("f50.connect") { monitor.connectSaved() }
                        .accessibilityIdentifier("settings.f50.reconnect")
                } else {
                    Button("f50.signIn") { monitor.isSignInPresented = true }
                        .disabled(monitor.isForgettingPassword)
                        .accessibilityIdentifier("settings.f50.signIn")
                }
            }
        }
        .help(Text(verbatim: F50Client.baseAddress))
        .onChange(of: monitor.savedNetworkID) { pendingForget = nil }
        .confirmationDialog("f50.confirmForget", isPresented: Binding(
            get: { pendingForget != nil },
            set: { if !$0 { pendingForget = nil } }
        ), titleVisibility: .visible, presenting: pendingForget) { networkID in
            Button("f50.forget", role: .destructive) { Task { await monitor.forgetPassword(for: networkID) } }
            Button("f50.cancel", role: .cancel) {}
        }
        .alert("f50.keychainError", isPresented: $monitor.keychainError) {}
        .sheet(isPresented: $monitor.isSignInPresented, onDismiss: {
            if monitor.state == .connecting { monitor.disconnect() }
        }) {
            F50SignInSheet(monitor: monitor)
        }
    }
}

struct F50SignInSheet: View {
    @ObservedObject var monitor: F50Monitor
    @State private var password = ""
    @State private var remember = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("f50.loginTitle", systemImage: "antenna.radiowaves.left.and.right")
                .font(.headline)
            SecureField("f50.password", text: $password)
                .textContentType(.password)
                .focused($focused)
                .disabled(monitor.state == .connecting)
                .onSubmit(connect)
                .accessibilityIdentifier("settings.f50.password")
            Toggle("f50.remember", isOn: $remember)
                .toggleStyle(.checkbox)
                .disabled(monitor.state == .connecting)
                .help(Text("f50.local"))
                .accessibilityIdentifier("settings.f50.remember")
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.f50.loginError")
            }
            HStack {
                if monitor.state == .connecting {
                    ProgressView().controlSize(.small)
                    Text("f50.connecting").foregroundStyle(.secondary)
                }
                Spacer()
                Button("f50.cancel") {
                    if monitor.state == .connecting { monitor.disconnect() }
                    monitor.isSignInPresented = false
                }
                .keyboardShortcut(.cancelAction)
                Button("f50.connect", action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || monitor.state == .connecting)
                    .accessibilityIdentifier("settings.f50.connect")
            }
        }
        .controlSize(.regular)
        .padding(20)
        .frame(width: 360)
        .onAppear { focused = true }
        .onChange(of: monitor.state) { _, state in
            if state != .connecting && state != .connected { focused = true }
        }
        .onDisappear { password = "" }
    }

    private var error: LocalizedStringKey? {
        switch monitor.state {
        case .rejected: "f50.invalidPassword"
        case .disconnected: "f50.unreachable"
        case .incompatible: "f50.incompatible"
        default: nil
        }
    }

    private func connect() {
        guard !password.isEmpty, monitor.state != .connecting else { return }
        monitor.connect(password: password, remember: remember)
        password = ""
    }
}
