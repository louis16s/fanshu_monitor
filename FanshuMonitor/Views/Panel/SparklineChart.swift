import SwiftUI

struct SparklineChart: View {
    let samples: [Double]
    let tint: Color

    var body: some View {
        Canvas { context, size in
            let recent = samples.suffix(24)
            guard size.width > 2, size.height > 2, !recent.isEmpty else { return }
            let baseline = size.height - 1
            let width = size.width - 2
            var line = Path()
            for (index, sample) in recent.enumerated() {
                let fraction = sample.isFinite ? min(1, max(0, sample / 100)) : 0
                let point = CGPoint(
                    x: 1 + width * CGFloat(index) / CGFloat(max(1, recent.count - 1)),
                    y: baseline - (baseline - 1) * fraction
                )
                if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
            }
            if recent.count == 1, let point = line.currentPoint {
                line.addLine(to: CGPoint(x: size.width - 1, y: point.y))
            }
            var area = line
            area.addLine(to: CGPoint(x: size.width - 1, y: baseline))
            area.addLine(to: CGPoint(x: 1, y: baseline))
            area.closeSubpath()
            context.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [tint.opacity(0.38), tint.opacity(0.03)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: baseline)
                )
            )
            context.stroke(line, with: .color(tint), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
        }
    }
}
