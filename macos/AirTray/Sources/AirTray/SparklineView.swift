import SwiftUI

/// 轻量平滑曲线 + 渐变填充（零第三方依赖）
struct SparklineView: View {
    let values: [Double]
    var color: Color = .green
    var minValue: Double? = nil
    var maxValue: Double? = nil

    var body: some View {
        Canvas { context, size in
            guard values.count >= 2 else {
                // 占位虚线
                var p = Path()
                p.move(to: CGPoint(x: 0, y: size.height * 0.7))
                p.addLine(to: CGPoint(x: size.width, y: size.height * 0.7))
                context.stroke(p, with: .color(color.opacity(0.3)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                return
            }
            let lo = minValue ?? (values.min() ?? 0)
            let hi = maxValue ?? (values.max() ?? 1)
            let span = max(hi - lo, 1.0)
            let stepX = size.width / CGFloat(values.count - 1)
            let pad: CGFloat = 4

            let pts = values.enumerated().map { (i, v) -> CGPoint in
                let x = CGFloat(i) * stepX
                let norm = (v - lo) / span
                let y = size.height - pad - CGFloat(norm) * (size.height - 2 * pad)
                return CGPoint(x: x, y: y)
            }

            let line = smoothPath(pts)
            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()

            context.fill(fill, with: .linearGradient(
                Gradient(colors: [color.opacity(0.25), color.opacity(0.02)]),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: 0, y: size.height)
            ))
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
    }

    private func smoothPath(_ pts: [CGPoint]) -> Path {
        var path = Path()
        path.move(to: pts[0])
        for i in 0..<pts.count - 1 {
            let p0 = i > 0 ? pts[i - 1] : pts[i]
            let p1 = pts[i]
            let p2 = pts[i + 1]
            let p3 = i + 2 < pts.count ? pts[i + 2] : p2
            let c1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6.0, y: p1.y + (p2.y - p0.y) / 6.0)
            let c2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6.0, y: p2.y - (p3.y - p1.y) / 6.0)
            path.addCurve(to: p2, control1: c1, control2: c2)
        }
        return path
    }
}
