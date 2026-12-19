import SwiftUI
import Combine

struct ContentView: View {
    @EnvironmentObject var store: SensorStore
    @EnvironmentObject var ota: OTAManager
    @EnvironmentObject var historySync: HistorySyncManager
    @State private var tick = Date()

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private func openHistory(_ metric: HistoryMetric) {
        NotificationCenter.default.post(name: .showHistoryWindow, object: nil, userInfo: ["metric": metric])
    }

    var body: some View {
        VStack(spacing: 12) {
            // 顶部标题栏 + 设备切换器
            HStack(spacing: 6) {
                Text("室内空气")
                    .font(.system(size: 16, weight: .semibold))
                if store.devices.count > 1 {
                    Menu {
                        ForEach(store.deviceOrder, id: \.self) { id in
                            if let d = store.devices[id] {
                                Button {
                                    store.selectDevice(id)
                                } label: {
                                    HStack {
                                        Circle().fill(d.isOnline(at: tick) ? Color.green : Color.gray).frame(width: 6, height: 6)
                                        Text(store.displayName(for: id))
                                        if store.selectedDeviceID == id { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(store.selectedDevice.map { store.displayName(for: $0.id) } ?? "选择设备")
                            Image(systemName: "chevron.down").font(.system(size: 8))
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    }
                    .menuIndicator(.hidden)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(store.isSelectionLocked)
                } else if let d = store.selectedDevice {
                    Text(d.alias)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { openHistory(.settings) } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .onHover { inside in
                    if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
            }
            .padding(.horizontal, 4)

            // 极简状态条（仅在刷机/校准/历史同步/出错时显示）
            if ota.inProgress {
                statusBar(text: "刷写固件 \(Int(ota.progress * 100))%", progress: ota.progress, spinning: true)
            } else if store.calibrating {
                statusBar(text: "处理中…", progress: nil, spinning: true)
            } else if historySync.inProgress {
                let st = historySync.activeState
                let suffix = historySync.activeDeviceID.flatMap { id in
                    store.devices.count > 1 ? " · \(store.displayName(for: id))" : nil
                } ?? ""
                let text = (st?.totalCount ?? 0) > 0
                    ? "同步历史 \(st!.receivedCount)/\(st!.totalCount)\(suffix)"
                    : "正在校时并同步历史…\(suffix)"
                statusBar(text: text, progress: st?.progress, spinning: true)
            } else if let msg = ota.statusText, msg.contains("❌") {
                statusBar(text: msg.replacingOccurrences(of: "❌ ", with: ""), progress: nil, spinning: false, isError: true)
            }

            if let r = store.latest {
                co2Card(r)
                gridCards(r)
            } else {
                emptyState
            }
        }
        .padding(14)
        .frame(width: 350)
        .background(Color(nsColor: .windowBackgroundColor))
        // Timer.publish 发出的是计划 fireDate，App Nap/合并触发时会落后于真实时钟，这里取真实当前时间
        .onReceive(timer) { _ in tick = Date() }
    }

    private func statusBar(text: String, progress: Double?, spinning: Bool, isError: Bool = false) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                if spinning { ProgressView().scaleEffect(0.55).frame(width: 10, height: 10) }
                Text(text)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isError ? .red : .secondary)
                Spacer()
            }
            if let p = progress {
                ProgressView(value: p)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - CO₂ 主卡片
    private func co2Card(_ r: AirReading) -> some View {
        let settling = store.isCO2Settling(at: tick)
        let level = AQLevel.co2(r.co2)
        let recent = store.history.filter { $0.date >= r.date.addingTimeInterval(-7200) }
        let vals = recent.compactMap { HistoryMetric.co2.value(of: $0) }
        let lo = Int(vals.min() ?? Double(r.co2))
        let hi = Int(vals.max() ?? Double(r.co2))

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("二氧化碳 CO₂", systemImage: "wind")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if settling {
                    Text("● 校准中")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.12))
                        .clipShape(Capsule())
                } else {
                    Text("● \(co2Title(level))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(level.color)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(level.color.opacity(0.14))
                        .clipShape(Capsule())
                }
            }

            if settling {
                HStack(spacing: 12) {
                    ProgressView().scaleEffect(0.9)
                    Text("校准中")
                        .font(.system(size: 36, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let until = store.co2SettlingUntil {
                        Text("\(max(0, Int(until.timeIntervalSince(tick).rounded(.up))))s")
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(height: 58)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: "\(r.co2)")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                    Text("ppm")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let d = store.co2Delta10m {
                        Text("\(d >= 0 ? "↗" : "↘") \(d >= 0 ? "+" : "")\(d)/10分")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(d > 50 ? .orange : (d < -50 ? .green : .secondary))
                    }
                }
            }

            co2Gauge(value: r.co2)

            VStack(alignment: .leading, spacing: 2) {
                Text(co2Headline(level))
                    .font(.system(size: 13, weight: .semibold))
                Text(co2Subtitle(level))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)

            VStack(spacing: 4) {
                HStack {
                    Text("过去 2 小时")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if vals.count > 1 {
                        Text("\(lo) - \(hi) ppm")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                SparklineView(values: vals, color: level.color, minValue: min(Double(lo) - 30, 400))
                    .frame(height: 44)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.04), radius: 4, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { openHistory(.co2) }
        .onHover { inside in
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }

    private func co2Gauge(value: Int) -> some View {
        let maxV: Double = 2500
        let pos = min(max(Double(value) / maxV, 0.01), 0.99)
        return GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .topLeading) {
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 3).fill(AQLevel.fresh.color.opacity(0.8)).frame(width: w * 0.40 - 2)
                    RoundedRectangle(cornerRadius: 3).fill(AQLevel.good.color.opacity(0.8)).frame(width: w * 0.15 - 2)
                    RoundedRectangle(cornerRadius: 3).fill(AQLevel.fair.color.opacity(0.8)).frame(width: w * 0.25 - 2)
                    RoundedRectangle(cornerRadius: 3).fill(AQLevel.poor.color.opacity(0.8)).frame(width: w * 0.20 - 3)
                }
                .frame(height: 9)
                Circle()
                    .fill(.white)
                    .stroke(AQLevel.co2(value).color, lineWidth: 2.5)
                    .frame(width: 13, height: 13)
                    .shadow(radius: 1)
                    .offset(x: max(0, min(w - 13, w * pos - 6.5)), y: -2)

                Text("800").font(.system(size: 9)).foregroundStyle(.tertiary)
                    .position(x: w * 0.40, y: 20)
                Text("1000").font(.system(size: 9)).foregroundStyle(.tertiary)
                    .position(x: w * 0.55, y: 20)
                Text("1500").font(.system(size: 9)).foregroundStyle(.tertiary)
                    .position(x: w * 0.80, y: 20)
            }
        }
        .frame(height: 30)
    }

    // MARK: - 2x3 网格卡片
    private func gridCards(_ r: AirReading) -> some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
        return LazyVGrid(columns: cols, spacing: 8) {
            metricCard(title: "PM2.5", value: r.pm25.map(String.init) ?? "--", unit: "µg/m³",
                       level: r.pm25 == nil ? .good : pmCardLevel(r), subtitle: pmCardSubtitle(r)) { openHistory(.pm25) }

            metricCard(title: "PM10", value: r.pm10.map(String.init) ?? "--", unit: "µg/m³",
                       level: r.pm10.map { AQLevel.pm10($0) } ?? .good,
                       subtitle: r.pm10.map { pmText($0) } ?? "暂无数据") { openHistory(.pm10) }

            if let hcho = r.hcho {
                metricCard(title: "甲醛", value: String(format: "%.2f", hcho), unit: "mg/m³",
                           level: hcho < 0.08 ? .fresh : .poor, subtitle: hcho < 0.08 ? "优" : "超标")
            } else {
                metricCard(title: "TVOC", value: "--", unit: "ppb", level: .good, subtitle: "未接模块")
            }

            metricCard(title: "温度", value: r.thValid ? String(format: "%.1f", r.temp) : "--", unit: "℃",
                       level: r.thValid ? tempLevel(r.temp) : .good,
                       subtitle: r.thValid ? tempText(r.temp) : "暂无数据") { openHistory(.temp) }

            metricCard(title: "湿度", value: r.thValid ? "\(Int(r.hum.rounded()))" : "--", unit: "%",
                       level: r.thValid ? humLevel(r.hum) : .good,
                       subtitle: r.thValid ? humText(r.hum) : "暂无数据") { openHistory(.hum) }

            connectionCard(r)
        }
    }

    private func metricCard(title: String, value: String, unit: String, level: AQLevel,
                            subtitle: String, onTap: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Circle().fill(level.dot).frame(width: 5, height: 5)
                Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
                if onTap != nil {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.quaternary)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.system(size: 21, weight: .semibold, design: .rounded))
                Text(unit).font(.system(size: 9)).foregroundStyle(.secondary)
            }
            Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { onTap?() }
        .onHover { inside in
            guard onTap != nil else { return }
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }

    private func connectionCard(_ r: AirReading) -> some View {
        let ago = Int(tick.timeIntervalSince(store.selectedDevice?.lastSeen ?? r.date))
        let online = store.selectedDevice?.isOnline(at: tick) ?? false
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Circle().fill(online ? Color.green : Color.orange).frame(width: 5, height: 5)
                Text(online ? "已连接" : "未广播").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text("\(max(0, ago)) 秒前")
                .font(.system(size: 17, weight: .semibold, design: .rounded))
            Text("每 6 秒更新").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - 空状态
    private var emptyState: some View {
        let offlineDevice = store.selectedDevice != nil
        return VStack(spacing: 10) {
            if !offlineDevice || store.btState != .poweredOn {
                ProgressView().scaleEffect(0.85)
            }
            Text(store.btState != .poweredOn ? "请开启蓝牙" : (offlineDevice ? "设备当前离线" : "等待设备广播…"))
                .font(.system(size: 13, weight: .medium))
            Text(offlineDevice ? "等待广播恢复实时数据，历史记录已保留" : "请关闭手机蓝牙")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if offlineDevice {
                Button("查看历史趋势") { openHistory(.co2) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 文案与分级辅助
    private func co2Title(_ l: AQLevel) -> String {
        switch l { case .fresh: return "清新"; case .good: return "良好"; case .fair: return "偏高"; case .poor: return "超标" }
    }
    private func co2Headline(_ l: AQLevel) -> String {
        switch l { case .fresh: return "空气清新"; case .good: return "空气良好"; case .fair: return "二氧化碳偏高"; case .poor: return "建议立即通风" }
    }
    private func co2Subtitle(_ l: AQLevel) -> String {
        switch l { case .fresh: return "适合专注工作"; case .good: return "适合日常活动"; case .fair: return "可适当开窗通风"; case .poor: return "长时间停留易困倦" }
    }
    private func pmText(_ v: Int) -> String { v <= 35 ? "优" : (v <= 75 ? "良" : "轻度污染") }

    private func pmCardLevel(_ r: AirReading) -> AQLevel {
        guard let st = store.pmStatus, !st.isStale(at: tick) else {
            return r.pm25.map { AQLevel.pm25($0) } ?? .good
        }
        switch st.state {
        case 2: return .fresh      // 测量中：绿点
        case 1: return .fair       // 预热中：橙点
        default: return .good      // 休眠中：黄点
        }
    }

    private func pmCardSubtitle(_ r: AirReading) -> String {
        if let st = store.pmStatus, let text = st.countdownSubtitle(at: tick) {
            return text
        }
        return r.pm25.map { pmText($0) } ?? "暂无数据"
    }

    private func tempLevel(_ t: Double) -> AQLevel { (18...28).contains(t) ? .fresh : .good }
    private func tempText(_ t: Double) -> String { t < 18 ? "偏冷" : (t > 28 ? "偏热" : "舒适") }
    private func humLevel(_ h: Double) -> AQLevel { (35...70).contains(h) ? .fresh : .good }
    private func humText(_ h: Double) -> String { h < 35 ? "干燥" : (h > 70 ? "潮湿" : "舒适") }
}
