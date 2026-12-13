import AppKit
import SwiftUI

/// Frequently opened panels can retain their content independently of sampling demand.
struct WindowResidentContent<Content: View>: View {
    var releasesContentWhenHidden = true
    let onVisibilityChanged: (Bool) -> Void
    @ViewBuilder let content: () -> Content
    @State private var isVisible = true
    @State private var lastSize: CGSize = .zero

    var body: some View {
        Group {
            if isVisible || !releasesContentWhenHidden {
                content()
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size
                    } action: { size in
                        if size.width > 0 && size.height > 0 {
                            lastSize = size
                        }
                    }
            } else {
                Color.clear.frame(width: lastSize.width, height: lastSize.height)
            }
        }
        .background {
            PanelWindowVisibilityTracker { visible in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    isVisible = visible
                }
                onVisibilityChanged(visible)
            }
        }
    }
}

struct TransparentWindowBackground: NSViewRepresentable {
    let colorSchemeOverride: ColorScheme?

    func makeNSView(context: Context) -> NSView {
        let nsView = TransparentBackgroundView()
        nsView.apply(colorSchemeOverride: colorSchemeOverride)
        return nsView
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let nsView = nsView as? TransparentBackgroundView else {
            return
        }

        nsView.apply(colorSchemeOverride: colorSchemeOverride)
    }
}

struct PanelWindowVisibilityTracker: NSViewRepresentable {
    let onVisibilityChanged: (Bool) -> Void

    func makeNSView(context: Context) -> NSView {
        PanelWindowVisibilityTrackingView(onVisibilityChanged: onVisibilityChanged)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let trackingView = nsView as? PanelWindowVisibilityTrackingView else {
            return
        }
        trackingView.onVisibilityChanged = onVisibilityChanged
        trackingView.reportCurrentVisibility()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? PanelWindowVisibilityTrackingView)?.stopTracking(reportHidden: true)
    }
}

@MainActor
private final class PanelWindowVisibilityTrackingView: NSView {
    var onVisibilityChanged: (Bool) -> Void
    private weak var trackedWindow: NSWindow?
    private var visibilityObservation: NSKeyValueObservation?
    private var lastReportedVisibility: Bool?
    private var reportTask: Task<Void, Never>?

    init(onVisibilityChanged: @escaping (Bool) -> Void) {
        self.onVisibilityChanged = onVisibilityChanged
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard trackedWindow !== window else {
            reportCurrentVisibility()
            return
        }

        stopTracking(reportHidden: false)
        trackedWindow = window
        guard let window else {
            reportCurrentVisibility()
            return
        }

        let tracker = WeakPanelWindowVisibilityTracker(self)
        visibilityObservation = window.observe(\.isVisible, options: [.initial, .new]) { _, _ in
            Task { @MainActor in
                tracker.value?.reportCurrentVisibility()
            }
        }
        // SwiftUI MenuBarExtra can order its window in/out without a useful
        // isVisible KVO callback. Key/occlusion notifications are independent
        // wake-ups; actual visibility still comes from the tracked NSWindow.
        for name in [NSWindow.didBecomeKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowVisibilityMayHaveChanged(_:)),
                name: name,
                object: window
            )
        }
    }

    func reportCurrentVisibility() {
        // Do not churn this task on every SwiftUI update. Read the current
        // window only when delivering, so a burst cannot replay an old value.
        guard reportTask == nil else { return }
        reportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.reportTask = nil
            self.report(visible: self.trackedWindow?.isVisible == true)
        }
    }

    func stopTracking(reportHidden: Bool) {
        visibilityObservation?.invalidate()
        visibilityObservation = nil
        if let trackedWindow {
            NotificationCenter.default.removeObserver(self, name: nil, object: trackedWindow)
        }
        trackedWindow = nil
        if reportHidden {
            reportCurrentVisibility()
        }
    }

    @objc private func windowVisibilityMayHaveChanged(_ notification: Notification) {
        reportCurrentVisibility()
    }

    private func report(visible: Bool) {
        guard lastReportedVisibility != visible else { return }
        lastReportedVisibility = visible
        onVisibilityChanged(visible)
    }
}

nonisolated private final class WeakPanelWindowVisibilityTracker: @unchecked Sendable {
    weak var value: PanelWindowVisibilityTrackingView?

    init(_ value: PanelWindowVisibilityTrackingView) {
        self.value = value
    }
}

private final class TransparentBackgroundView: NSView {
    private weak var configuredWindow: NSWindow?
    private var appliedAppearanceName: NSAppearance.Name?
    private var currentColorSchemeOverride: ColorScheme?
    private var applyTask: Task<Void, Never>?

    deinit {
        applyTask?.cancel()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()

        scheduleApply()
    }

    func apply(colorSchemeOverride: ColorScheme?) {
        currentColorSchemeOverride = colorSchemeOverride
        scheduleApply()
    }

    private func scheduleApply() {
        applyTask?.cancel()
        applyTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, let window = self.window else { return }
            self.configure(window)
            self.applyAppearance(to: window)
        }
    }

    private func applyAppearance(to window: NSWindow) {
        guard let currentColorSchemeOverride else {
            guard appliedAppearanceName != nil else { return }
            appliedAppearanceName = nil
            window.appearance = nil
            window.contentView?.appearance = nil
            return
        }

        let appearanceName: NSAppearance.Name = currentColorSchemeOverride == .dark ? .darkAqua : .aqua
        guard appliedAppearanceName != appearanceName else { return }

        appliedAppearanceName = appearanceName
        let appearance = NSAppearance(named: appearanceName)
        window.appearance = appearance
        window.contentView?.appearance = appearance
    }

    private func configure(_ window: NSWindow) {
        guard configuredWindow !== window else { return }
        configuredWindow = window
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView?.superview?.wantsLayer = true
        window.contentView?.superview?.layer?.backgroundColor = NSColor.clear.cgColor

        var parent = superview
        while let current = parent {
            current.wantsLayer = true
            current.layer?.backgroundColor = NSColor.clear.cgColor
            parent = current.superview
        }
    }
}
