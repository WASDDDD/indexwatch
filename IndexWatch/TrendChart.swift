import SwiftUI

struct TrendChart: View {
    let points: [TrendPoint]
    let color: Color
    let format: (Double) -> String
    var height: CGFloat = 170

    var body: some View {
        ZStack {
            if points.count < 2 {
                Text(points.isEmpty ? "等待采样…" : "再写入一次心跳即可绘制趋势")
                    .font(.caption)
                    .foregroundStyle(Theme.textFaint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Canvas { context, size in
                    let ys = points.map { $0.v }
                    let yMin = ys.min() ?? 0
                    let yMax = ys.max() ?? 1
                    let rawSpan = yMax - yMin
                    let span = rawSpan > 0 ? rawSpan : max(abs(yMax) * 0.02, 1)
                    let lo = yMin - span * 0.14
                    let hi = yMax + span * 0.14
                    let ts = points.map { $0.t }
                    let t0 = ts.min() ?? 0
                    let t1 = ts.max() ?? 1
                    let tSpan = max(t1 - t0, 1)
                    let left: CGFloat = 4
                    let right: CGFloat = 4
                    let topPad: CGFloat = 8
                    let bottomPad: CGFloat = 22
                    let plotW = max(1, size.width - left - right)
                    let plotH = max(1, size.height - topPad - bottomPad)

                    func px(_ t: Double) -> CGFloat {
                        left + CGFloat((t - t0) / tSpan) * plotW
                    }
                    func py(_ v: Double) -> CGFloat {
                        topPad + plotH - CGFloat((v - lo) / (hi - lo)) * plotH
                    }

                    // Horizontal grid
                    for i in 0...2 {
                        let gv = lo + (hi - lo) * Double(i) / 2
                        let gy = py(gv)
                        var grid = Path()
                        grid.move(to: CGPoint(x: left, y: gy))
                        grid.addLine(to: CGPoint(x: size.width - right, y: gy))
                        context.stroke(grid, with: .color(Color.white.opacity(0.06)),
                                       style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        let label = Text(format(gv)).font(.system(size: 9, weight: .medium))
                            .foregroundColor(Color.white.opacity(0.4))
                        context.draw(label, at: CGPoint(x: left + 2, y: gy - 7), anchor: .leading)
                    }

                    // Line + area
                    var line = Path()
                    var area = Path()
                    for (i, p) in points.enumerated() {
                        let pt = CGPoint(x: px(p.t), y: py(p.v))
                        if i == 0 {
                            line.move(to: pt)
                            area.move(to: CGPoint(x: pt.x, y: topPad + plotH))
                            area.addLine(to: pt)
                        } else {
                            line.addLine(to: pt)
                            area.addLine(to: pt)
                        }
                    }
                    if let last = points.last {
                        area.addLine(to: CGPoint(x: px(last.t), y: topPad + plotH))
                        area.closeSubpath()
                    }
                    context.fill(area, with: .linearGradient(
                        Gradient(colors: [color.opacity(0.38), color.opacity(0.02)]),
                        startPoint: CGPoint(x: 0, y: topPad),
                        endPoint: CGPoint(x: 0, y: topPad + plotH)))
                    context.stroke(line, with: .color(color),
                                   style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                    if let last = points.last {
                        let pt = CGPoint(x: px(last.t), y: py(last.v))
                        let dot = Path(ellipseIn: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8))
                        context.fill(dot, with: .color(color))
                        let halo = Path(ellipseIn: CGRect(x: pt.x - 8, y: pt.y - 8, width: 16, height: 16))
                        context.stroke(halo, with: .color(color.opacity(0.25)), lineWidth: 2)
                    }

                    // Time labels
                    let startLabel = Text(Fmt.clock(Date(timeIntervalSince1970: t0)))
                        .font(.system(size: 9)).foregroundColor(Color.white.opacity(0.4))
                    let endLabel = Text(Fmt.clock(Date(timeIntervalSince1970: t1)))
                        .font(.system(size: 9)).foregroundColor(Color.white.opacity(0.4))
                    context.draw(startLabel, at: CGPoint(x: left, y: size.height - 6), anchor: .leading)
                    context.draw(endLabel, at: CGPoint(x: size.width - right, y: size.height - 6), anchor: .trailing)
                }
            }
        }
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.18)))
    }
}
