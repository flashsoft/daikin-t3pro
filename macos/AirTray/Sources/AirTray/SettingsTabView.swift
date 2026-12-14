import SwiftUI
import AppKit
import Combine

struct SettingsTabView: View {
    @EnvironmentObject var store: SensorStore
    @EnvironmentObject var ota: OTAManager
    @State private var tick = Date()
    @State private var aliasText = ""
    @State private var showCalConfirm = false
    @State private var showUnbindConfirm = false

    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let isOnline = store.lastUpdate.map { tick.timeIntervalSince($0) < 15 } ?? false
        let busy = store.calibrating || ota.inProgress

        VStack(spacing: 16) {
            // 顶部 3 张状态卡片（与图表页统计卡片同款）
            HStack(spacing: 12) {
                statusCard(title: "固件版本",
                           value: store.latest?.fwVersion.map { "v\($0)" } ?? "--",
                           color: .primary)
                statusCard(title: "连接状态",
                           value: isOnline ? "已连接" : "未广播",
                           color: isOnline ? .green : .secondary)
                statusCard(title: "传感器",
                           value: sensorSummary,
                           color: sensorAllOk ? .green : .orange)
            }

            // 下方全宽设置卡片
            VStack(spacing: 0) {
                // 设备名称 + 多设备切换
                HStack {
                    Text("设备名称").foregroundStyle(.secondary)
                    Spacer()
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
                        .frame(width: 130)
                    }
                    TextField("备注名", text: $aliasText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .onSubmit { saveAlias() }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)

                if let st = store.pmStatus {
                    HStack {
                        Text("PM2.5 模块").foregroundStyle(.secondary)
                        Spacer()
                        Text(pmModuleText(st))
                            .font(.system(size: 12))
                            .foregroundStyle(st.state == 0 ? .blue : (st.state == 1 ? .orange : .green))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    Divider().padding(.leading, 14)
                }

                HStack {
                    Text("开机自动启动").foregroundStyle(.secondary)
                    Spacer()
                    Toggle("", isOn: $store.launchAtLogin).labelsHidden().toggleStyle(.switch)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                Divider().padding(.leading, 14)

                // 米家绑定 / 解绑（状态与操作合一，不重复）
                HStack {
                    Text("米家绑定").foregroundStyle(.secondary)
                    Spacer()
                    if let msg = store.calibrationMessage, !store.calibrating,
                       msg.contains("配对") || msg.contains("清除") {
                        Text(shortCalStatus(msg))
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    }
                    if store.latest?.bound == true {
                        Button("解绑", role: .destructive) { showUnbindConfirm = true }
                            .disabled(busy)
                    } else {
                        Button("绑定") { store.enterBindMode() }
                            .disabled(busy || store.latest == nil)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)

                // CO₂ 校准
                HStack {
                    Text("CO₂ 校准").foregroundStyle(.secondary)
                    Spacer()
                    if store.calibrating {
                        ProgressView().scaleEffect(0.6).frame(width: 12, height: 12)
                        Text("处理中…").font(.system(size: 11)).foregroundStyle(.secondary)
                    } else if let msg = store.calibrationMessage {
                        Text(shortCalStatus(msg))
                            .font(.system(size: 11))
                            .foregroundStyle(msg.contains("成功") || msg.contains("清除") ? .green : .secondary)
                    }
                    Button("校准零点 (420ppm)") { showCalConfirm = true }
                        .disabled(busy || store.latest == nil)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)

                // 固件升级
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("固件升级").foregroundStyle(.secondary)
                        if let r = store.latest, r.fwVersion != nil {
                            Text(r.otaReady ? "蓝牙 OTA 可用 · \(r.bootSlotName)" : "当前分区表不支持蓝牙 OTA")
                                .font(.system(size: 11))
                                .foregroundStyle(r.otaReady ? .green : .orange)
                        }
                        Spacer()
                        if let msg = ota.statusText, !ota.inProgress {
                            Text(shortOTAStatus(msg))
                                .font(.system(size: 11))
                                .foregroundStyle(msg.contains("成功") ? .green : (msg.contains("❌") ? .red : .secondary))
                        }
                        if ota.inProgress {
                            Text("\(Int(ota.progress * 100))%").font(.system(size: 12, design: .monospaced))
                            Button("取消") { ota.cancel() }
                        } else {
                            Button("选择固件 (.bin)…") { pickFirmware() }
                                .disabled(busy || store.latest == nil || store.latest?.otaReady == false)
                        }
                    }
                    if ota.inProgress {
                        ProgressView(value: ota.progress)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .font(.system(size: 13))
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            HStack {
                Spacer()
                Button("退出应用") { NSApplication.shared.terminate(nil) }
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { aliasText = store.selectedDevice?.alias ?? "" }
        .onChange(of: store.selectedDeviceID) { _, _ in aliasText = store.selectedDevice?.alias ?? "" }
        .onDisappear { saveAlias() }
        .onReceive(timer) { tick = $0 }
        .confirmationDialog("在室外新鲜空气稳定后校准？", isPresented: $showCalConfirm, titleVisibility: .visible) {
            Button("校准为 420ppm") { store.calibrateCO2(ppm: 420) }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("清除绑定并重启？", isPresented: $showUnbindConfirm, titleVisibility: .visible) {
            Button("清除绑定", role: .destructive) { store.unbindMijia() }
            Button("取消", role: .cancel) {}
        }
    }

    private var sensorAllOk: Bool {
        guard let h = store.latest?.health else { return false }
        return (h & 0x07) == 0x07
    }

    private var sensorSummary: String {
        guard let h = store.latest?.health else { return "--" }
        if (h & 0x07) == 0x07 { return "全部正常" }
        var bad: [String] = []
        if h & 1 == 0 { bad.append("TH") }
        if h & 2 == 0 { bad.append("CO₂") }
        if h & 4 == 0 { bad.append("PM") }
        return bad.joined(separator: " ") + " 异常"
    }

    private func pmModuleText(_ st: PMWorkStatus) -> String {
        let now = Date()
        let el = st.liveElapsed(at: now)
        let rem = st.liveRemain(at: now)
        let elStr = String(format: "%d分%02d秒", el / 60, el % 60)
        let remStr = String(format: "%d分%02d秒", rem / 60, rem % 60)
        if st.state == 0 {
            return "休眠中 · 已休眠 \(elStr) · \(remStr)后开启"
        }
        return "\(st.stateText) · 已开启 \(elStr) · 剩余 \(remStr)"
    }

    private func statusCard(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func saveAlias() {
        guard let id = store.selectedDeviceID else { return }
        store.renameDevice(id, alias: aliasText)
    }

    private func pickFirmware() {
        let panel = NSOpenPanel()
        panel.title = "选择固件 (.bin)"
        panel.allowedContentTypes = [.data]
        panel.allowsOtherFileTypes = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let defaultDir = repoRoot.appendingPathComponent("esp32/t3pro_adv/build")
        if FileManager.default.fileExists(atPath: defaultDir.path) {
            panel.directoryURL = defaultDir
        }
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            if let (central, p) = store.bleTarget() {
                ota.start(central: central, peripheral: p, fileURL: url)
            } else {
                ota.statusText = "❌ 未找到设备广播"
            }
        }
    }

    private func shortOTAStatus(_ s: String) -> String {
        if s.contains("成功") { return "刷写成功" }
        if s.contains("取消") { return "已取消" }
        if let r = s.range(of: "❌ ") { return String(s[r.upperBound...]) }
        return s
    }

    private func shortCalStatus(_ s: String) -> String {
        if s.contains("约 1 分钟") { return "校准已下发，约 1 分钟生效" }
        if s.contains("校准成功") { return "校准成功" }
        if s.contains("已清除米家绑定") { return "绑定已清除" }
        return s.replacingOccurrences(of: "❌ ", with: "")
    }

    private func statusColor(_ s: String) -> Color {
        s.contains("失败") || s.contains("超时") ? .red : .green
    }
}
