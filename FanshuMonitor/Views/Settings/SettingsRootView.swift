import AppKit
import SwiftUI

struct SettingsRootView: View {
    @ObservedObject var settings: MonitorSettings
    let f50: F50Monitor?
    @ObservedObject var mouseController: MouseControlController
    @ObservedObject var lockScreenController: LockScreenPolicyController
    let updateChecker: UpdateChecker
    @State private var selection: SettingsRoute = .general

    var body: some View {
        settingsContent
        .frame(width: SettingsWindowMetrics.width, height: SettingsWindowMetrics.height)
        .fixedSize()
        .background(SettingsWindowTracker(selection: $selection))
    }

    private var settingsContent: some View {
        HStack(spacing: 0) {
            SettingsSidebar(selection: $selection, settings: settings)
                .frame(width: SettingsWindowMetrics.sidebarWidth)
                .background(.bar)

            Divider()

            detailView
                .frame(
                    width: SettingsWindowMetrics.width - SettingsWindowMetrics.sidebarWidth - 1,
                    height: SettingsWindowMetrics.height
                )
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: SettingsWindowMetrics.width, height: SettingsWindowMetrics.height)
        .fixedSize()
    }

    @ViewBuilder
    private var detailView: some View {
        switch selection {
        case .general:
            GeneralSettingsView(settings: settings)
        case .lockScreen:
            LockScreenSettingsView(settings: settings, controller: lockScreenController)
        case .mouse:
            MouseSettingsView(settings: settings, controller: mouseController)
        case .module(let kind):
            ModuleSettingsView(kind: kind, settings: settings)
        case .displayModule:
            DisplayModuleSettingsView(settings: settings)
        case .f50:
            F50SettingsView(settings: settings, monitor: f50)
        case .about:
            AboutSettingsView(settings: settings, updateChecker: updateChecker)
        }
    }
}

struct SettingsWindowTracker: NSViewRepresentable {
    @Binding var selection: SettingsRoute

    func makeNSView(context: Context) -> NSView {
        SettingsWindowTrackingView(frame: .zero) { tab in
            Task { @MainActor in
                if let route = tab.route {
                    selection = route
                }
            }
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let view = nsView as? SettingsWindowTrackingView {
            view.onTabChanged = { tab in
                Task { @MainActor in
                    if let route = tab.route {
                        selection = route
                    }
                }
            }
            view.registerWindowIfNeeded()
        }
    }
}

@MainActor
private final class SettingsWindowTrackingView: NSView {
    var onTabChanged: ((SettingsTab) -> Void)?
    private weak var registeredWindow: NSWindow?

    init(frame frameRect: NSRect, onTabChanged: @escaping (SettingsTab) -> Void) {
        self.onTabChanged = onTabChanged
        super.init(frame: frameRect)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(routeDidChange(_:)),
            name: SettingsWindowPresenter.routeChangeNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func routeDidChange(_ note: Notification) {
        guard let tabValue = note.userInfo?[SettingsWindowPresenter.tabUserInfoKey] as? String,
              let tab = SettingsTab(rawValue: tabValue) else { return }
        onTabChanged?(tab)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerWindowIfNeeded()
    }

    func registerWindowIfNeeded() {
        guard let window, registeredWindow !== window else { return }
        registeredWindow = window
        // SwiftUI can attach the view during an AppKit layout pass.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            window.setStableSettingsSize()
            SettingsWindowPresenter.register(window)
        }
    }
}

private extension NSWindow {
    func setStableSettingsSize() {
        let size = SettingsWindowMetrics.contentSize
        contentMinSize = size
        contentMaxSize = size
        let currentSize = contentView?.frame.size ?? .zero
        guard SettingsWindowMetrics.needsResize(currentSize: currentSize, targetSize: size) else {
            return
        }
        setContentSize(size)
    }
}

extension SettingsTab {
    var route: SettingsRoute? {
        switch self {
        case .general:
            return .general
        case .lockScreen:
            return .lockScreen
        case .mouse:
            return .mouse
        case .f50:
            return .f50
        case .about:
            return .about
        }
    }
}
