import SwiftUI

struct HistoryWindowView: View {
    @EnvironmentObject var store: SensorStore
    @State private var rangeHours: Double = 24

    private var metric: HistoryMetric { store.historyMetric }
    private var isSettings: Bool { metric == .settings }

    private var filtered: [AirReading] {
        let cutoff = Date().addingTimeInterval(-rangeHours * 3600)
        return store.history.filter { $0.date >= cutoff }
    }

    private func value(of r: AirReading) -> Double {
        switch metric {
        case .co2: return Double(r.co2)
        case .pm25: return Double(r.pm25)
        case .pm10: return Double(r.pm10)
        case .temp: return r.temp
        case .hum: return r.hum
        case .settings: return 0
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            // 顶部 Tab 栏
            HStack {
                if store.devices.count > 1 {
                    Picker("", selection: Binding(
                        get: { store.selectedDeviceID },
                        set: { store.selectedDeviceID = $0 }
                    )) {
                        ForEach(store.deviceOrder, id: \.self) { id in
                            Text(store.displayName(for: id)).tag(Optional(id))
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 120)
                }
                Spacer()
                Picker("指标", selection: Binding(
                    get: { store.historyMetric },
                    set: { store.historyMetric = $0 }
                )) {
                    ForEach(HistoryMetric.allCases) { m in
                        if m == .settings {
                            Label("设置", systemImage: "gearshape").tag(m)
                        } else {
                            Text(m.rawValue).tag(m)
                        }
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 340)
                .labelsHidden()
            }

            if isSettings {
                SettingsTabView()
            } else {
                chartContent
            }
        }
        .padding(20)
        .frame(minWidth: 680, minHeight: 420)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var chartContent: some View {
        let pts = filtered
        let vals = pts.map { value(of: $0) }

        return VStack(spacing: 16) {
            let settling = metric == .co2 && store.isCO2Settling(at: Date())
            HStack(spacing: 12) {
                if settling {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前").font(.system(size: 11)).foregroundStyle(.secondary)
                        Text("校准中")
                            .font(.system(size: 20, weight: .semibold, design: .rounded))
                            .foregroundStyle(.blue)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color.primary.opacity(0.04))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    statBox(title: "当前", value: vals.last, unit: metric.unit, color: metric.color)
                }
                statBox(title: "平均", value: vals.isEmpty ? nil : vals.reduce(0, +) / Double(vals.count), unit: metric.unit, color: .secondary)
                statBox(title: "最高", value: vals.max(), unit: metric.unit, color: .secondary)
                statBox(title: "最低", value: vals.min(), unit: metric.unit, color: .secondary)
            }

            VStack(spacing: 0) {
                HStack {
                    if metric == .pm25, let st = store.pmStatus {
                        TimelineView(.periodic(from: .now, by: 1.0)) { ctx in
                            HStack(spacing: 6) {
                                Circle().fill(pmStateColor(st.state)).frame(width: 6, height: 6)
                                Text(pmStatusDetail(st, at: ctx.date))
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text("历史趋势")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("范围", selection: $rangeHours) {
                        Text("24 小时").tag(24.0)
                        Text("3 天").tag(72.0)
                        Text("7 天").tag(168.0)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 96)
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                if vals.count >= 2, let first = pts.first, let last = pts.last {
                    ChartCanvas(values: vals, color: metric.color, unit: metric.unit)
                        .padding(.top, 8)
                        .padding(.trailing, 16)
                    HStack {
                        Text(axisTime(first.date))
                        Spacer()
                        Text("共 \(pts.count) 个采样点")
                        Spacer()
                        Text(axisTime(last.date))
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 48)
                    .padding(.bottom, 10)
                } else {
                    Text("暂无足够数据")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func pmStateColor(_ s: UInt8) -> Color {
        switch s { case 2: return .green; case 1: return .orange; default: return .blue }
    }

    private func pmStatusDetail(_ st: PMWorkStatus, at now: Date) -> String {
        let el = st.liveElapsed(at: now)
        let rem = st.liveRemain(at: now)
        let elStr = String(format: "%02d:%02d", el / 60, el % 60)
        let remStr = String(format: "%02d:%02d", rem / 60, rem % 60)
        if st.state == 0 {
            return "PM2.5 休眠中 · 已休眠 \(elStr) · \(remStr) 后开启"
        }
        return "PM2.5 \(st.stateText) · 已开启 \(elStr) · 剩余 \(remStr)"
    }

    private func axisTime(_ d: Date) -> String {
        if rangeHours > 24 {
            return d.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
        }
        return d.formatted(date: .omitted, time: .shortened)
    }

    private func statBox(title: String, value: Double?, unit: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value.map { formatVal($0) } ?? "--")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
                Text(unit).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func formatVal(_ v: Double) -> String {
        switch metric {
        case .co2, .pm25, .pm10: return String(format: "%.0f", v)
        case .temp, .hum: return String(format: "%.1f", v)
        case .settings: return ""
        }
    }
}

/// 带 Y 轴刻度与水平网格线的大图表
struct ChartCanvas: View {
    let values: [Double]
    let color: Color
    let unit: String

    var body: some View {
        HStack(spacing: 8) {
            let lo = values.min() ?? 0
            let hi = values.max() ?? 1
            let pad = max((hi - lo) * 0.15, metricMinPad)
            let yMax = hi + pad
            let yMin = max(0, lo - pad)

            VStack {
                Text(label(yMax)).frame(height: 14)
                Spacer()
                Text(label((yMax + yMin) / 2)).frame(height: 14)
                Spacer()
                Text(label(yMin)).frame(height: 14)
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: 40, alignment: .trailing)

            Canvas { context, size in
                for i in 0...4 {
                    let y = size.height * CGFloat(i) / 4.0
                    var grid = Path()
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(grid, with: .color(.primary.opacity(0.07)), lineWidth: 1)
                }

                // 7 天数据点较多时按像素列聚合降采样，保证绘制流畅
                let plotValues = downsample(values, maxPoints: max(2, Int(size.width)))
                let span = max(yMax - yMin, 1)
                let stepX = size.width / CGFloat(plotValues.count - 1)
                let pts = plotValues.enumerated().map { (i, v) -> CGPoint in
                    CGPoint(x: CGFloat(i) * stepX,
                            y: size.height - CGFloat((v - yMin) / span) * size.height)
                }

                var line = Path()
                line.move(to: pts[0])
                for i in 1..<pts.count {
                    let p0 = pts[i - 1], p1 = pts[i]
                    let midX = (p0.x + p1.x) / 2
                    line.addCurve(to: p1, control1: CGPoint(x: midX, y: p0.y), control2: CGPoint(x: midX, y: p1.y))
                }

                var fill = line
                fill.addLine(to: CGPoint(x: size.width, y: size.height))
                fill.addLine(to: CGPoint(x: 0, y: size.height))
                fill.closeSubpath()

                context.fill(fill, with: .linearGradient(
                    Gradient(colors: [color.opacity(0.25), color.opacity(0.02)]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)
                ))
                context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))

                if let last = pts.last {
                    let rect = CGRect(x: last.x - 4, y: last.y - 4, width: 8, height: 8)
                    context.fill(Path(ellipseIn: rect), with: .color(color))
                }
            }
        }
    }

    private func downsample(_ vals: [Double], maxPoints: Int) -> [Double] {
        guard vals.count > maxPoints, maxPoints > 1 else { return vals }
        var out: [Double] = []
        out.reserveCapacity(maxPoints)
        let bucket = Double(vals.count) / Double(maxPoints)
        for i in 0..<maxPoints {
            let s = Int(Double(i) * bucket)
            let e = min(vals.count, max(s + 1, Int(Double(i + 1) * bucket)))
            let slice = vals[s..<e]
            out.append(slice.reduce(0, +) / Double(slice.count))
        }
        return out
    }

    private var metricMinPad: Double {
        unit == "℃" || unit == "%" ? 1.0 : 20.0
    }

    private func label(_ v: Double) -> String {
        unit == "℃" || unit == "%" ? String(format: "%.1f", v) : String(format: "%.0f", v)
    }
}
