import SwiftUI
import AppKit
import Combine

struct SettingsTabView: View {
    @EnvironmentObject var store: SensorStore
    @EnvironmentObject var ota: OTAManager
    @EnvironmentObject var historySync: HistorySyncManager
    @State private var tick = Date()
    @State private var aliasText = ""
    @State private var showCalConfirm = false
    @State private var showUnbindConfirm = false
    @State private var showReflashConfirm = false
    @State private var actionDeviceID: UUID?

    private static let bundledFirmware = BundledFirmware.load()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let isOnline = store.selectedDevice?.isOnline(at: tick) ?? false
        let busy = store.isSelectionLocked
        let otaDisabled = busy || !isOnline || store.latest?.canAttemptOTA == false

        ScrollView {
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
                            set: { store.selectDevice($0) }
                        )) {
                            ForEach(store.deviceOrder, id: \.self) { id in
                                Text(store.displayName(for: id)).tag(Optional(id))
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(width: 130)
                        .disabled(busy)
                    }
                    TextField("备注名", text: $aliasText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .onSubmit { saveAlias(for: store.selectedDeviceID) }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)

                if let st = store.pmStatus {
                    HStack {
                        Text("PM2.5 模块").foregroundStyle(.secondary)
                        Spacer()
                        Text(st.detailText(at: tick) ?? "等待设备刷新…")
                            .font(.system(size: 12))
                            .foregroundStyle(st.isStale(at: tick) ? Color.secondary
                                             : (st.state == 0 ? .blue : (st.state == 1 ? .orange : .green)))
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
                        Button("解绑", role: .destructive) {
                            actionDeviceID = store.selectedDeviceID
                            showUnbindConfirm = true
                        }
                        .disabled(busy || !isOnline)
                    } else {
                        Button("绑定") { store.enterBindMode() }
                            .disabled(busy || !isOnline)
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
                    Button("校准零点 (420ppm)") {
                        actionDeviceID = store.selectedDeviceID
                        showCalConfirm = true
                    }
                    .disabled(busy || !isOnline)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)

                // 历史同步（校时 + 10 分钟增量补回）
                HStack(spacing: 8) {
                    Text("历史同步").foregroundStyle(.secondary)
                    Spacer()
                    historySyncStatusView
                    Button("立即同步") {
                        if let id = store.selectedDeviceID {
                            historySync.syncNow(for: id, at: tick)
                        }
                    }
                    .disabled(busy || !isOnline || !historySync.canManualSync(for: store.selectedDeviceID, at: tick))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider().padding(.leading, 14)

                // 固件升级
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("固件升级").foregroundStyle(.secondary)
                        if let r = store.latest, r.fwVersion != nil {
                            if r.reportsOTACapability {
                                Text(r.otaReady ? "蓝牙 OTA 可用 · \(r.bootSlotName)" : "当前分区表不支持蓝牙 OTA")
                                    .font(.system(size: 11))
                                    .foregroundStyle(r.otaReady ? .green : .orange)
                            } else {
                                Text("旧固件未上报 OTA 分区，可直接尝试升级")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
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
                        }
                    }
                    if ota.inProgress {
                        ProgressView(value: ota.progress)
                    } else {
                        HStack(spacing: 8) {
                            if let fw = Self.bundledFirmware {
                                Text("内置固件 v\(fw.version.description)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                switch fw.action(forDeviceVersion: store.latest?.fwVersion) {
                                case .upgrade:
                                    Button("一键升级到 v\(fw.version.description)") { startBundledOTA(fw) }
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                        .disabled(otaDisabled)
                                case .reinstall:
                                    if store.latest?.fwVersion == fw.version.description {
                                        Text("已是最新")
                                            .font(.system(size: 11))
                                            .foregroundStyle(.green)
                                    }
                                    Button("重新刷入") { showReflashConfirm = true }
                                        .controlSize(.small)
                                        .disabled(otaDisabled)
                                case .newerOnDevice:
                                    Text("设备版本高于内置固件")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                Button("选择 .bin…") { pickFirmware() }
                                    .controlSize(.small)
                                    .disabled(otaDisabled)
                            } else {
                                Spacer()
                                Button("选择固件 (.bin)…") { pickFirmware() }
                                    .disabled(otaDisabled)
                            }
                        }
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
        .frame(maxWidth: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { aliasText = store.selectedDevice?.alias ?? "" }
        .onChange(of: store.selectedDeviceID) { oldID, _ in
            saveAlias(for: oldID)
            aliasText = store.selectedDevice?.alias ?? ""
        }
        .onDisappear { saveAlias(for: store.selectedDeviceID) }
        // 同上：避免 Timer.publish 的 fireDate 滞后导致倒计时出现负数
        .onReceive(timer) { _ in tick = Date() }
        .confirmationDialog("在室外新鲜空气稳定后校准？", isPresented: $showCalConfirm, titleVisibility: .visible) {
            Button("校准为 420ppm") { store.calibrateCO2(ppm: 420, for: actionDeviceID) }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("清除绑定并重启？", isPresented: $showUnbindConfirm, titleVisibility: .visible) {
            Button("清除绑定", role: .destructive) { store.unbindMijia(for: actionDeviceID) }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("设备已是该版本，仍要重新刷入内置固件？", isPresented: $showReflashConfirm, titleVisibility: .visible) {
            Button("重新刷入") {
                if let fw = Self.bundledFirmware { startBundledOTA(fw) }
            }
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

    @ViewBuilder
    private var historySyncStatusView: some View {
        let selectedID = store.selectedDeviceID
        let st = historySync.state(for: selectedID)
        let supported = store.selectedDevice?.historySupported == true

        if !supported || st.phase == .unsupported {
            Text("当前固件不支持")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else if historySync.inProgress {
            ProgressView().scaleEffect(0.6).frame(width: 12, height: 12)
            if historySync.activeDeviceID == selectedID {
                Text(st.totalCount > 0 ? "同步中 \(st.receivedCount)/\(st.totalCount)" : "校时同步中…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                Text("其他设备同步中…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        } else if st.phase == .queued {
            Text("排队等待同步…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else if st.phase == .failed, let err = st.errorMessage {
            Text(err)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .lineLimit(1)
        } else if let last = st.lastSyncAt {
            Text(st.lastAddedCount > 0
                 ? "最近 \(formatSyncTime(last)) · 补回 \(st.lastAddedCount) 条"
                 : "最近 \(formatSyncTime(last)) · 已是最新")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        } else {
            Text("等待自动同步")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private func formatSyncTime(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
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

    private func saveAlias(for id: UUID?) {
        guard let id else { return }
        store.renameDevice(id, alias: aliasText)
    }

    /// 一键刷入内置固件：写入备用 OTA 分区、设备校验通过才切换，过程中可取消
    private func startBundledOTA(_ fw: BundledFirmware) {
        guard !store.isSelectionLocked else {
            ota.statusText = "❌ 设备正忙，请稍后再试"
            return
        }
        if let (central, p) = store.bleTarget() {
            ota.start(central: central, peripheral: p, fileURL: fw.url)
        } else {
            ota.statusText = "❌ 未找到设备广播"
        }
    }

    private func pickFirmware() {
        let targetID = store.selectedDeviceID
        let panel = NSOpenPanel()
        panel.title = "选择固件 (.bin)"
        panel.allowedContentTypes = [.data]
        panel.allowsOtherFileTypes = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let defaultDir = repoRoot.appendingPathComponent("esp32/t3pro_adv/build")
        if FileManager.default.fileExists(atPath: defaultDir.path) {
            panel.directoryURL = defaultDir
        }
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            guard !store.isSelectionLocked else {
                ota.statusText = "❌ 设备正忙，请稍后再试"
                return
            }
            guard store.selectedDeviceID == targetID else {
                ota.statusText = "❌ 设备已切换，请重新选择固件"
                return
            }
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
