import AppKit
import Foundation

enum FestivalIcon: String, CaseIterable {
    case automatic, classic, spring, lantern, dragonBoat, moon, halloween, christmas, newYear

    var title: String {
        switch self {
        case .automatic: String(localized: "holiday.automatic")
        case .classic: String(localized: "holiday.classic")
        case .spring: String(localized: "holiday.spring")
        case .lantern: String(localized: "holiday.lantern")
        case .dragonBoat: String(localized: "holiday.dragonBoat")
        case .moon: String(localized: "holiday.moon")
        case .halloween: String(localized: "holiday.halloween")
        case .christmas: String(localized: "holiday.christmas")
        case .newYear: String(localized: "holiday.newYear")
        }
    }

    func resolved(at date: Date, zone: TimeZone = .current) -> Self {
        guard self == .automatic else { return self }
        var solar = Calendar(identifier: .gregorian)
        solar.timeZone = zone
        let day = solar.dateComponents([.month, .day], from: date)
        switch (day.month, day.day) {
        case (12, 24), (12, 25): return .christmas
        case (1, 1): return .newYear
        case (10, 31): return .halloween
        default: break
        }
        var lunar = Calendar(identifier: .chinese)
        lunar.timeZone = zone
        let parts = lunar.dateComponents([.month, .day, .isLeapMonth], from: date)
        guard parts.isLeapMonth != true, let month = parts.month, let number = parts.day else { return .classic }
        switch (month, number) {
        case (1, 1...7): return .spring
        case (1, 15): return .lantern
        case (5, 5): return .dragonBoat
        case (8, 15): return .moon
        default: return .classic
        }
    }
}

enum MenuBarComputeRingIcon {
    static func image(load: Double, frame: Int, darkMode: Bool, loadLevel: MenuBarComputeLoadLevel, festival: FestivalIcon = .classic) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        image.lockFocus()

        NSGraphicsContext.current?.imageInterpolation = .high
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: 18, height: 18).fill()

        let style = MenuBarComputeRingImageStyle(load: load, frame: frame, darkMode: darkMode, loadLevel: loadLevel)
        if festival == .classic || festival == .automatic {
            drawRing(style: style)
        } else {
            drawFestival(festival, style: style)
        }

        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    struct Contour {
        let path: CGPath
        let length: CGFloat

        init(_ vertices: [(Double, Double)], rounding: CGFloat = 0.28) {
            let points = vertices.map { CGPoint(x: $0.0, y: $0.1) }
            let shape = CGMutablePath()
            let start = points[0]
            shape.move(to: start)
            for i in 1..<points.count {
                let corner = points[i]
                func inset(toward p: CGPoint) -> CGPoint {
                    CGPoint(x: corner.x + (p.x - corner.x) * rounding,
                            y: corner.y + (p.y - corner.y) * rounding)
                }
                shape.addLine(to: inset(toward: points[i - 1]))
                shape.addQuadCurve(to: inset(toward: points[(i + 1) % points.count]), control: corner)
            }
            shape.addLine(to: start)
            let flat = shape.flattened(threshold: 0.015)
            var last = start
            var distance: CGFloat = 0
            flat.applyWithBlock { element in
                guard element.pointee.type == .addLineToPoint else { return }
                let point = element.pointee.points[0]
                distance += hypot(point.x - last.x, point.y - last.y)
                last = point
            }
            path = flat
            length = distance
        }
    }

    // Clockwise from the crown, in the menu item's 18-point coordinate space.
    static let contours: [FestivalIcon: Contour] = [
        .spring: Contour([(9,16.8),(12.3,16.8),(12.3,15),(16.4,13),(16.4,7),
                          (12,5),(12,3.6),(10.2,3.6),(10.2,1),(7.8,1),(7.8,3.6),
                          (6,3.6),(6,5),(1.6,7),(1.6,13),(5.7,15),(5.7,16.8)]),
        .lantern: Contour([(9,15.7),(12.4,15.7),(15.4,13),(15.4,10.6),(17,10.6),
                           (15.4,5),(12,3.4),(12,1.8),(6,1.8),(6,3.4),(2.6,5),
                           (1,10.6),(2.6,10.6),(2.6,13),(5.6,15.7)]),
        .dragonBoat: Contour([(9,16.7),(11.6,16.7),(17.8,5),(15.6,1.5),(2.4,1.5),
                              (0.2,5),(6.4,16.7)], rounding: 0.45),
        .moon: Contour([(9,16.8),(14,15.5),(17,11),(16.4,5.6),(12,1.4),(6,1.4),
                        (1,5),(4.5,5.4),(8.4,8),(9.6,12),(8,16.8)], rounding: 0.45),
        .halloween: Contour([(9,16.6),(12,16.6),(11.4,14.3),(15,14),(17,11),
                             (16.5,5),(13,1.7),(9,2.6),(5,1.7),(1.5,5),(1,11),
                             (3,14),(7,14.3),(7,16.6)], rounding: 0.4),
        .christmas: Contour([(9,17),(13.8,12),(11.5,12),(15.5,8),(12.6,8),(16.8,4),
                             (10.6,4),(10.6,1.2),(7.4,1.2),(7.4,4),(1.2,4),(5.4,8),
                             (2.5,8),(6.5,12),(4.2,12)], rounding: 0.14),
        .newYear: Contour([(9,17),(11,13),(15.4,15.4),(13,11),(17,9),(13,7),
                          (15.4,2.6),(11,5),(9,1),(7,5),(2.6,2.6),(5,7),(1,9),
                          (5,11),(2.6,15.4),(7,13)], rounding: 0.16)
    ]

    private static func drawFestival(_ icon: FestivalIcon, style: MenuBarComputeRingImageStyle) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let outline = contours[icon] else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        let gold = NSColor(srgbRed: 1, green: 0.78, blue: 0.22, alpha: 1)
        let pine = NSColor(srgbRed: 0.02, green: 0.58, blue: 0.37, alpha: 1)
        let coral = NSColor(srgbRed: 0.92, green: 0.20, blue: 0.21, alpha: 1)
        let cream = NSColor(srgbRed: 1, green: 0.95, blue: 0.79, alpha: 1)
        let body: NSColor
        switch icon {
        case .spring, .lantern, .newYear: body = coral
        case .christmas, .dragonBoat: body = pine
        case .moon: body = gold
        case .halloween: body = .systemOrange
        case .automatic, .classic: return
        }
        // Clip the artwork and stroke the meter with the exact same silhouette.
        ctx.saveGState()
        ctx.addPath(outline.path)
        ctx.clip()
        ctx.setFillColor(body.cgColor)
        ctx.fill(outline.path.boundingBoxOfPath)
        func stroke(_ points: [CGPoint], _ color: NSColor, _ width: CGFloat) {
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(width)
            ctx.addLines(between: points)
            ctx.strokePath()
        }
        func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: NSColor) {
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: x, y: y, width: w, height: h))
        }
        switch icon {
        case .spring:
            oval(5.6, 5.8, 6.8, 8.5, .systemOrange)
            oval(6.7, 5.8, 4.6, 8.5, coral)
            for y in [5.4, 14.6] {
                stroke([.init(x: 5, y: y), .init(x: 13, y: y)], gold, 1.45)
            }
        case .lantern:
            oval(3.1, 8.6, 6.1, 6, cream)
            oval(9.1, 8.6, 5.8, 6, cream)
            stroke([.init(x: 1, y: 9), .init(x: 17, y: 9)], gold, 1.3)
            stroke([.init(x: 6, y: 4), .init(x: 12, y: 4)], gold, 1)
        case .dragonBoat:
            stroke([.init(x: 3, y: 10), .init(x: 14, y: 1)], cream, 1.4)
            stroke([.init(x: 15, y: 10), .init(x: 8.4, y: 5.6)], cream, 1.4)
        case .moon:
            oval(11.5, 8, 2.6, 2.6, .systemOrange)
            oval(9.3, 5.8, 1.5, 1.5, .systemOrange)
        case .halloween:
            stroke([.init(x: 9, y: 14), .init(x: 10, y: 17)], pine, 3.5)
            for x in [4.3, 10.7] { oval(x, 8.2, 3, 3, .black) }
            stroke([.init(x: 5.8, y: 6.5), .init(x: 9, y: 5), .init(x: 12.2, y: 6.5)], .black, 1.3)
        case .christmas:
            oval(7.8, 11.8, 2.4, 2.4, gold)
            oval(6.2, 8.6, 2.1, 2.1, cream)
            oval(9.4, 6.4, 2.5, 2.5, gold)
            stroke([.init(x: 9, y: 1), .init(x: 9, y: 3.8)], .systemBrown, 3)
        case .newYear:
            ctx.translateBy(x: 9, y: 9)
            for i in 0..<8 {
                stroke([.init(x: 0, y: 2), .init(x: 0, y: 5.3)], i.isMultiple(of: 2) ? gold : cream, 1.15)
                ctx.rotate(by: .pi / 4)
            }
            oval(-1, -1, 2, 2, gold)
        case .automatic, .classic: break
        }
        ctx.restoreGState()
        if icon == .moon { oval(3.4, 9.5, 3, 3, gold) }
        ctx.setLineWidth(1.35)
        ctx.setStrokeColor(style.trackColor.cgColor)
        ctx.addPath(outline.path)
        ctx.strokePath()
        if style.progress > 0 {
            ctx.saveGState()
            ctx.setStrokeColor(style.tint.cgColor)
            if style.progress < 1 {
                ctx.setLineDash(phase: 0, lengths: [outline.length * style.progress, outline.length])
            }
            ctx.addPath(outline.path)
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    private static func drawRing(style: MenuBarComputeRingImageStyle) {
        let center = NSPoint(x: 9, y: 9)
        let ringRect = NSRect(
            x: center.x - style.ringSize / 2,
            y: center.y - style.ringSize / 2,
            width: style.ringSize,
            height: style.ringSize
        )

        style.trackColor.setStroke()
        let trackInset = (18 - style.trackSize) / 2
        let trackRect = NSRect(x: trackInset, y: trackInset, width: style.trackSize, height: style.trackSize)
        let track = NSBezierPath(ovalIn: trackRect)
        track.lineWidth = style.trackWidth
        track.stroke()

        drawArc(
            in: ringRect,
            progress: style.progress,
            lineWidth: style.lineWidth,
            color: style.tint
        )

        style.coreBackplateColor.setFill()
        NSBezierPath(
            ovalIn: NSRect(
                x: center.x - style.coreBackplateSize / 2,
                y: center.y - style.coreBackplateSize / 2,
                width: style.coreBackplateSize,
                height: style.coreBackplateSize
            )
        ).fill()

        style.coreColor.setFill()
        NSBezierPath(
            ovalIn: NSRect(
                x: center.x - style.coreSize / 2,
                y: center.y - style.coreSize / 2,
                width: style.coreSize,
                height: style.coreSize
            )
        ).fill()
    }

    private static func drawArc(in rect: NSRect, progress: Double, lineWidth: CGFloat, color: NSColor) {
        let path = NSBezierPath()
        path.appendArc(
            withCenter: NSPoint(x: rect.midX, y: rect.midY),
            radius: rect.width / 2,
            startAngle: 90,
            endAngle: 90 - CGFloat(progress * 360),
            clockwise: true
        )
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
    }
}

private struct MenuBarComputeRingImageStyle {
    let load: Double
    let frame: Int
    let darkMode: Bool
    let loadLevel: MenuBarComputeLoadLevel

    private var normalizedLoad: Double {
        min(1, max(0, load / 100))
    }

    private var linearPulse: Double {
        let phase = Double(frame % 48) / 48
        return phase < 0.5 ? phase * 2 : (1 - phase) * 2
    }

    var progress: Double {
        ComputeLoadModel.ringProgress(for: load)
    }

    var tint: NSColor {
        let alpha = 0.72 + normalizedLoad * 0.24
        return ink.withAlphaComponent(alpha)
    }

    var trackColor: NSColor {
        ink.withAlphaComponent(darkMode ? 0.34 : 0.28)
    }

    var coreColor: NSColor {
        loadLevel.coreColor(darkMode: darkMode)
            .withAlphaComponent((darkMode ? 0.76 : 0.88) + normalizedLoad * 0.10 + linearPulse * 0.03)
    }

    var lineWidth: CGFloat {
        CGFloat(1.9 + normalizedLoad * 0.55)
    }

    var ringSize: CGFloat {
        13.0
    }

    var coreSize: CGFloat {
        CGFloat(3.0 + normalizedLoad * 1.9)
    }

    var coreBackplateSize: CGFloat {
        coreSize + 1.8
    }

    var trackSize: CGFloat {
        13.2
    }

    var trackWidth: CGFloat {
        1.35
    }

    var coreBackplateColor: NSColor {
        darkMode
            ? NSColor.black.withAlphaComponent(0.48)
            : NSColor.white.withAlphaComponent(0.76)
    }

    private var ink: NSColor {
        darkMode ? .white : .black
    }
}

enum MenuBarComputeLoadLevel {
    case idle
    case working
    case busy
    case stressed

    func coreColor(darkMode: Bool) -> NSColor {
        switch self {
        case .idle:
            return darkMode
                ? NSColor(red: 0.34, green: 0.86, blue: 0.66, alpha: 1)
                : NSColor(red: 0.08, green: 0.50, blue: 0.34, alpha: 1)
        case .working:
            return darkMode
                ? NSColor(red: 0.32, green: 0.88, blue: 0.72, alpha: 1)
                : NSColor(red: 0.00, green: 0.55, blue: 0.42, alpha: 1)
        case .busy:
            return darkMode
                ? NSColor(red: 1.00, green: 0.74, blue: 0.32, alpha: 1)
                : NSColor(red: 0.80, green: 0.44, blue: 0.06, alpha: 1)
        case .stressed:
            return darkMode
                ? NSColor(red: 1.00, green: 0.38, blue: 0.34, alpha: 1)
                : NSColor(red: 0.78, green: 0.12, blue: 0.10, alpha: 1)
        }
    }
}
