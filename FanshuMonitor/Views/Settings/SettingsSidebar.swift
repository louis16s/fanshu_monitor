import SwiftUI

enum SettingsRoute: Hashable {
    case general
    case lockScreen
    case mouse
    case module(MonitorKind)
    case displayModule
    case f50
    case about
}

struct SettingsSidebar: View {
    @Binding var selection: SettingsRoute
    @ObservedObject var settings: MonitorSettings

    var body: some View {
        List(selection: $selection) {
            Section {
                Label(String(localized: "settings.sidebar.general"), systemImage: "gearshape")
                    .tag(SettingsRoute.general)

                Label("settings.sidebar.lock-screen", systemImage: "lock")
                    .tag(SettingsRoute.lockScreen)

                Label("settings.sidebar.mouse", systemImage: "computermouse")
                    .tag(SettingsRoute.mouse)
            }

            Section(String(localized: "settings.sidebar.modules")) {
                ForEach(MonitorKind.settingsOrder) { kind in
                    Label {
                        Text(kind == .codex ? "Codex" : kind.title)
                            .foregroundStyle(settings.isVisible(kind) ? .primary : .secondary)
                            .strikethrough(!settings.isVisible(kind), color: .secondary)
                    } icon: {
                        Image(systemName: kind.symbol)
                            .foregroundStyle(settings.isVisible(kind) ? .primary : .secondary)
                            .opacity(settings.isVisible(kind) ? 1 : 0.48)
                    }
                        .tag(SettingsRoute.module(kind))
                }

                Label(String(localized: "settings.sidebar.display"), systemImage: "display")
                    .tag(SettingsRoute.displayModule)
                Label {
                    Text("F50")
                        .strikethrough(!settings.f50Enabled)
                } icon: {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                }
                .foregroundStyle(settings.f50Enabled ? .primary : .secondary)
                .tag(SettingsRoute.f50)
            }

            Section {
                Label(String(localized: "settings.sidebar.about"), systemImage: "info.circle")
                    .tag(SettingsRoute.about)
            }
        }
        .listStyle(.sidebar)
        .controlSize(.small)
        .font(.callout)
    }
}
