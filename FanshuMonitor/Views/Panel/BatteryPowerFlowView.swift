import AppKit
import QuartzCore
import SwiftUI

nonisolated struct BatteryPowerFlowPresentation: Equatable, Sendable {
    let isConnectedToPower: Bool
    let adapterInputWatts: Double?
    let systemLoadWatts: Double?
    let batteryWatts: Double?

    init(metrics: [MonitorMetric], isConnectedToPower: Bool) {
        self.isConnectedToPower = isConnectedToPower
        adapterInputWatts = isConnectedToPower ? Self.watts(metrics, named: "adapter-input") : nil
        systemLoadWatts = Self.watts(metrics, named: "system-load")
        let flow = Self.watts(metrics, named: "battery-flow")
        batteryWatts = !isConnectedToPower && (flow ?? 0) > 0 ? nil : flow
    }

    var batteryIsSupplying: Bool {
        (batteryWatts ?? 0) <= -0.05
    }

    var batteryIsCharging: Bool {
        (batteryWatts ?? 0) >= 0.05
    }

    var batteryTitle: String {
        if batteryIsCharging { return String(localized: "power-flow.charging") }
        if batteryIsSupplying { return String(localized: "power-flow.discharging") }
        return String(localized: "power-flow.battery")
    }

    var batteryMagnitude: Double? {
        batteryWatts.map(abs)
    }

    enum Route { case split, assist, battery }

    var route: Route {
        guard isConnectedToPower else { return .battery }
        return batteryIsSupplying ? .assist : .split
    }

    var inputFraction: Double { fraction(adapterInputWatts) }

    var systemFraction: Double {
        fraction(systemLoadWatts)
    }

    var batteryFraction: Double {
        fraction(batteryMagnitude)
    }

    var hasActiveFlow: Bool {
        (systemLoadWatts ?? 0) >= 0.05 ||
            (isConnectedToPower && ((adapterInputWatts ?? 0) >= 0.05 || batteryIsCharging || batteryIsSupplying))
    }

    private var allocationTotal: Double {
        let input = max(adapterInputWatts ?? 0, 0)
        let allocated = max(systemLoadWatts ?? 0, 0) + (batteryIsSupplying ? 0 : max(batteryWatts ?? 0, 0))
        return max(input, allocated, batteryMagnitude ?? 0, 0.01)
    }

    private func fraction(_ value: Double?) -> Double {
        min(max((value ?? 0) / allocationTotal, 0), 1)
    }

    private static func watts(_ metrics: [MonitorMetric], named name: MetricID) -> Double? {
        guard let value = metrics.first(where: { $0.name == name })?.value else {
            return nil
        }
        let normalized = value
            .replacingOccurrences(of: "W", with: "")
            .replacingOccurrences(of: "瓦", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != "--", let watts = Double(normalized), watts.isFinite else {
            return nil
        }
        return watts
    }
}

nonisolated enum PowerFlowAnimationPolicy {
    static let inputColor = NSColor.systemBlue
    static let cycleDuration: TimeInterval = 1.15
    static let pitch: CGFloat = 24

    // Phase zero is the junction, not the start of each independent stroke.
    static func incomingPhase(_ path: CGPath) -> CGFloat {
        var previous = CGPoint.zero
        var length: CGFloat = 0
        path.flattened(threshold: 0.01).applyWithBlock { element in
            guard element.pointee.type != .closeSubpath else { return }
            let point = element.pointee.points[0]
            if element.pointee.type == .addLineToPoint {
                length += hypot(point.x - previous.x, point.y - previous.y)
            }
            previous = point
        }
        return -length.truncatingRemainder(dividingBy: pitch)
    }

    static func endpointY(height: Double) -> (system: Double, battery: Double) {
        (height * 0.75, height * 0.25)
    }

    static func shouldAnimate(
        isActive: Bool,
        reduceMotion: Bool,
        hasActiveFlow: Bool
    ) -> Bool {
        isActive && !reduceMotion && hasActiveFlow
    }
}

struct BatteryPowerFlowRow: View {
    let metrics: [MonitorMetric]
    let isConnectedToPower: Bool
    let isActive: Bool
    let theme: MonitorPanelTheme

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var presentation: BatteryPowerFlowPresentation {
        BatteryPowerFlowPresentation(metrics: metrics, isConnectedToPower: isConnectedToPower)
    }

    private var tint: Color {
        theme.moduleTint(for: .battery)
    }

    var body: some View {
        let presentation = presentation
        VStack(spacing: 7) {
            Rectangle()
                .fill(theme.rowSeparator(for: .battery))
                .frame(height: 1)
                .padding(.leading, 28)

            HStack(spacing: 6) {
                VStack(spacing: 5) {
                    flowNode(
                        title: presentation.isConnectedToPower
                            ? String(localized: "power-flow.input")
                            : String(localized: "power-flow.battery"),
                        value: presentation.isConnectedToPower
                            ? formatted(presentation.adapterInputWatts)
                            : formatted(presentation.batteryMagnitude),
                        symbol: presentation.isConnectedToPower ? "powerplug.fill" : "battery.75percent",
                        color: presentation.isConnectedToPower ? Color(nsColor: PowerFlowAnimationPolicy.inputColor) : .orange
                    )
                    if presentation.route == .assist {
                        flowNode(title: presentation.batteryTitle, value: formatted(presentation.batteryMagnitude),
                                 symbol: "battery.75percent", color: .orange)
                    }
                }
                .frame(width: 62)

                PowerFlowCanvas(
                    presentation: presentation,
                    tint: tint,
                    isActive: isActive,
                    reduceMotion: reduceMotion
                )
                .frame(maxWidth: .infinity, minHeight: 54, maxHeight: 54)

                VStack(spacing: 5) {
                    flowNode(
                        title: String(localized: "power-flow.system"),
                        value: formatted(presentation.systemLoadWatts),
                        symbol: "desktopcomputer",
                        color: tint
                    )

                    if presentation.route == .split {
                        flowNode(
                            title: presentation.batteryTitle,
                            value: formatted(presentation.batteryMagnitude),
                            symbol: presentation.batteryIsCharging ? "battery.100percent.bolt" : "battery.75percent",
                            color: presentation.batteryIsCharging ? .green : .secondary
                        )
                        .opacity(presentation.batteryIsCharging || presentation.batteryIsSupplying ? 1 : 0.65)
                    }
                }
                .frame(width: 76)
            }
            .padding(.leading, 28)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)
        }
    }

    private func flowNode(title: String, value: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 11)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .panelCaptionFont(size: 9)
                    .foregroundStyle(theme.captionText)
                    .lineLimit(1)
                Text(value)
                    .panelMonoFont(size: 10, weight: .semibold)
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            PanelPasteboard.copy(value)
        }
    }

    private func formatted(_ watts: Double?) -> String {
        guard let watts else { return "--" }
        return String(format: watts >= 100 ? "%.0f W" : "%.1f W", watts)
    }

    private var accessibilitySummary: String {
        let source = presentation.isConnectedToPower
            ? "\(String(localized: "power-flow.input")) \(formatted(presentation.adapterInputWatts))"
            : "\(String(localized: "power-flow.battery")) \(formatted(presentation.batteryMagnitude))"
        let system = "\(String(localized: "power-flow.system")) \(formatted(presentation.systemLoadWatts))"
        guard presentation.isConnectedToPower else { return "\(source), \(system)" }
        return "\(source), \(system), \(presentation.batteryTitle) \(formatted(presentation.batteryMagnitude))"
    }
}

private struct PowerFlowCanvas: NSViewRepresentable {
    let presentation: BatteryPowerFlowPresentation
    let tint: Color
    let isActive: Bool
    let reduceMotion: Bool

    func makeNSView(context: Context) -> PowerFlowLayerView {
        PowerFlowLayerView()
    }

    func updateNSView(_ view: PowerFlowLayerView, context: Context) {
        view.configure(
            presentation: presentation,
            tint: NSColor(tint),
            shouldAnimate: PowerFlowAnimationPolicy.shouldAnimate(
                isActive: isActive,
                reduceMotion: reduceMotion,
                hasActiveFlow: presentation.hasActiveFlow
            )
        )
    }
}

private final class PowerFlowLayerView: NSView {
    private final class Branch {
        let track = CAShapeLayer()
        let pulse = CAShapeLayer()
        private var incomingPath: CGPath?

        func attach(to parent: CALayer) {
            for shape in [track, pulse] {
                shape.fillColor = nil
                shape.lineCap = .butt
                parent.addSublayer(shape)
            }
            pulse.lineDashPattern = [7, NSNumber(value: Double(PowerFlowAnimationPolicy.pitch - 7))]
            pulse.zPosition = 2
            pulse.lineCap = .round
            pulse.masksToBounds = true
        }

        func hide() {
            track.isHidden = true
            pulse.isHidden = true
            pulse.removeAnimation(forKey: "flow")
        }

        func draw(_ path: CGPath, color: NSColor, fraction: Double, moving: Bool, incoming: Bool = false) {
            let active = fraction > 0
            track.zPosition = active ? 1 : 0
            track.isHidden = false
            track.path = path
            track.lineWidth = active ? 1.4 + 2.6 * fraction : 1.2
            track.strokeColor = active ? color.withAlphaComponent(moving ? 0.58 : 0.78).cgColor
                : NSColor.systemGray.withAlphaComponent(0.35).cgColor
            pulse.isHidden = !moving || !active
            guard !pulse.isHidden else {
                pulse.removeAnimation(forKey: "flow")
                return
            }
            // Clip only the ends of the branch, preserving rounded moving dashes.
            let clip = path.boundingBoxOfPath.insetBy(dx: 0, dy: -3)
            pulse.bounds = clip
            pulse.position = CGPoint(x: clip.midX, y: clip.midY)
            pulse.path = path
            if incoming {
                if incomingPath != path {
                    pulse.lineDashPhase = PowerFlowAnimationPolicy.incomingPhase(path)
                    incomingPath = path
                }
            } else {
                incomingPath = nil
                pulse.lineDashPhase = 0
            }
            pulse.lineWidth = track.lineWidth
            pulse.strokeColor = color.cgColor
            guard pulse.animation(forKey: "flow") == nil else { return }
            // Advance by two full dash periods so the loop has no visible seam.
            let animation = CABasicAnimation(keyPath: "lineDashPhase")
            animation.fromValue = 0
            animation.toValue = -2 * PowerFlowAnimationPolicy.pitch
            animation.isAdditive = true
            animation.duration = PowerFlowAnimationPolicy.cycleDuration
            // Rejoining branches follow the same clock even after a zero-watt pause.
            let now = CACurrentMediaTime()
            animation.beginTime = pulse.convertTime(now - now.truncatingRemainder(dividingBy: animation.duration), from: nil)
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            pulse.add(animation, forKey: "flow")
        }
    }

    private let input = Branch()
    private let system = Branch()
    private let battery = Branch()
    private var presentation: BatteryPowerFlowPresentation?
    private var tint = NSColor.controlAccentColor
    private var shouldAnimate = false
    private var renderedBounds = CGRect.null

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        if let layer {
            for branch in [input, system, battery] { branch.attach(to: layer) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        if renderedBounds != bounds { updatePaths() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePaths()
    }

    func configure(presentation: BatteryPowerFlowPresentation, tint: NSColor, shouldAnimate: Bool) {
        guard self.presentation != presentation || self.tint != tint
            || self.shouldAnimate != shouldAnimate || renderedBounds != bounds else { return }
        self.presentation = presentation
        self.tint = tint
        self.shouldAnimate = shouldAnimate
        updatePaths()
    }

    private func updatePaths() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        renderedBounds = bounds
        guard window != nil, let p = presentation, bounds.width > 6, bounds.height > 4 else {
            input.hide()
            system.hide()
            battery.hide()
            return
        }
        let left = CGPoint(x: 2, y: bounds.midY)
        let right = CGPoint(x: bounds.maxX - 2, y: bounds.midY)
        let y = PowerFlowAnimationPolicy.endpointY(height: bounds.height)
        switch p.route {
        case .split:
            let joint = CGPoint(x: bounds.width * 0.35, y: bounds.midY)
            input.draw(linePath(from: left, to: joint), color: PowerFlowAnimationPolicy.inputColor,
                       fraction: p.inputFraction, moving: shouldAnimate, incoming: true)
            system.draw(curvePath(from: joint, to: CGPoint(x: right.x, y: y.system)),
                        color: tint, fraction: p.systemFraction, moving: shouldAnimate)
            battery.draw(curvePath(from: joint, to: CGPoint(x: right.x, y: y.battery)),
                         color: .systemGreen, fraction: p.batteryFraction, moving: shouldAnimate)
        case .assist:
            let joint = CGPoint(x: bounds.width * 0.65, y: bounds.midY)
            input.draw(curvePath(from: CGPoint(x: left.x, y: y.system), to: joint),
                       color: PowerFlowAnimationPolicy.inputColor, fraction: p.inputFraction, moving: shouldAnimate, incoming: true)
            battery.draw(curvePath(from: CGPoint(x: left.x, y: y.battery), to: joint),
                         color: .systemOrange, fraction: p.batteryFraction, moving: shouldAnimate, incoming: true)
            system.draw(linePath(from: joint, to: right), color: tint, fraction: p.systemFraction, moving: shouldAnimate)
        case .battery:
            input.hide()
            battery.hide()
            system.draw(linePath(from: left, to: right), color: .systemOrange,
                        fraction: p.systemFraction, moving: shouldAnimate)
        }
    }

    private func linePath(from start: CGPoint, to end: CGPoint) -> CGPath {
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)
        return path
    }

    private func curvePath(from start: CGPoint, to end: CGPoint) -> CGPath {
        let control1 = CGPoint(x: start.x + (end.x - start.x) * 0.44, y: start.y)
        let control2 = CGPoint(x: start.x + (end.x - start.x) * 0.58, y: end.y)
        let path = CGMutablePath()
        path.move(to: start)
        path.addCurve(to: end, control1: control1, control2: control2)
        return path
    }
}
