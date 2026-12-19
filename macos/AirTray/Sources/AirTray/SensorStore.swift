import Foundation
import CoreBluetooth
import SwiftUI
import ServiceManagement

extension Notification.Name {
    static let showHistoryWindow = Notification.Name("com.daikin.airtray.showHistoryWindow")
}

struct AirReading: Identifiable {
    let id = UUID()
    let date: Date
    let seq: UInt16
    let temp: Double       // ℃
    let hum: Double        // %
    let co2: Int           // ppm
    let pm25: Int?         // µg/m³ (nil = 无效/未测量)
    let pm10: Int?         // µg/m³ (nil = 无效/未测量)
    let hcho: Double?      // mg/m³ (nil = 无模块)
    let battery: Int       // %
    let health: UInt8      // bit0 TH, bit1 CO2, bit2 PM, bit3 HCHO
    let bound: Bool
    let fwVersion: String? // 固件版本，如 "1.1.8"
    let otaReady: Bool     // 是否存在可用备用 OTA 分区（v1.1.7 起上报）
    let bootSlot: Int      // 0=其他/factory, 1=ota_0, 2=ota_1
    var historyReady: Bool = false // 是否存在可用历史分区（v1.1.8 起上报，state bit5）
    var thValid: Bool = true       // 温湿度是否有效（历史记录 th_valid=0 时为 false）
    var co2Valid: Bool = true      // CO₂ 是否有效（历史记录 co2_valid=0 时为 false）

    var bootSlotName: String {
        switch bootSlot { case 1: return "ota_0"; case 2: return "ota_1"; default: return "factory" }
    }

    /// state bit2/bit3~4（OTA 能力与槽位）自 v1.1.7 起才上报；更早固件这几位恒为 0，不能据此判定不支持 OTA
    var reportsOTACapability: Bool {
        Self.version(fwVersion, atLeast: (1, 1, 7))
    }

    /// 是否允许发起蓝牙 OTA：已上报能力时按 otaReady；未上报的旧固件允许尝试（无备用分区时固件会安全拒绝 BEGIN）
    var canAttemptOTA: Bool {
        !reportsOTACapability || otaReady
    }

    static func version(_ s: String?, atLeast target: (Int, Int, Int)) -> Bool {
        guard let v = FirmwareVersion(s) else { return false }
        return v >= FirmwareVersion(major: target.0, minor: target.1, patch: target.2)
    }
}

struct HistoryMergeContext: Equatable {
    let bootFirstSeq: UInt32
    let epochNow: UInt32
    let uptimeNow: UInt32
}

struct HistoryMergeResult: Equatable {
    var inserted: Int = 0
    var skippedDuplicate: Int = 0
    var skippedOldBoot: Int = 0
    var skippedOutOfRange: Int = 0
    var skippedNoData: Int = 0
    var maxSeq: UInt32? = nil
}

struct PMWorkStatus {
    let state: UInt8          // 0=休眠中 1=预热中 2=测量中
    let elapsedSec: Int       // 当前阶段已持续秒数
    let remainSec: Int        // 距下次状态切换秒数
    let cycleSec: Int         // 完整周期秒数
    let updatedAt: Date

    var stateText: String {
        switch state {
        case 1: return "预热中"
        case 2: return "测量中"
        default: return "休眠中"
        }
    }

    /// v1.1.9+ 扫描响应 [10..13] 派发时间戳；旧固件为 nil
    var sampleTimestamp: UInt32? = nil
    /// v1.1.9+ [9].bit1：true=Unix UTC 秒，false=开机秒数
    var timestampIsEpoch: Bool = false

    /// 本地广播约 6s 派发一次扫描响应，超过 20s 没有真实新样本即视为过期
    static let staleAfter: TimeInterval = 20

    func isStale(at now: Date) -> Bool {
        now.timeIntervalSince(updatedAt) > Self.staleAfter
    }

    func liveRemain(at now: Date) -> Int {
        let dt = max(0, Int(now.timeIntervalSince(updatedAt)))
        return max(0, remainSec - dt)
    }
    func liveElapsed(at now: Date) -> Int {
        let dt = max(0, Int(now.timeIntervalSince(updatedAt)))
        return elapsedSec + dt
    }

    static func mmss(_ s: Int) -> String {
        String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 小卡片副标题；过期返回 nil（回退到空气质量文案），剩余归零时提示即将切换而不是卡在 00:00
    func countdownSubtitle(at now: Date) -> String? {
        guard !isStale(at: now) else { return nil }
        let rem = liveRemain(at: now)
        if state == 0 {
            return rem > 0 ? "休眠 · \(Self.mmss(rem))后开启" : "休眠 · 即将开启"
        }
        return rem > 0 ? "\(stateText) · 剩\(Self.mmss(rem))" : "\(stateText) · 即将切换"
    }

    /// 设置页 / 历史页详细状态；过期返回 nil
    func detailText(at now: Date) -> String? {
        guard !isStale(at: now) else { return nil }
        let el = Self.mmss(liveElapsed(at: now))
        let rem = liveRemain(at: now)
        if rem <= 0 {
            return "\(stateText) · 已持续 \(el) · 即将切换"
        }
        let remStr = Self.mmss(rem)
        if state == 0 {
            return "休眠中 · 已休眠 \(el) · \(remStr) 后开启"
        }
        return "\(stateText) · 已开启 \(el) · 剩余 \(remStr)"
    }
}

struct DeviceState: Identifiable {
    let id: UUID                  // CBPeripheral.identifier
    var peripheral: CBPeripheral?
    var alias: String             // 用户备注名
    var latest: AirReading?
    var history: [AirReading] = []
    var lastUpdate: Date?
    var lastSeen: Date?
    var lastSeq: UInt16?
    var pmStatus: PMWorkStatus?
    var historySupported: Bool = false // 广播 state bit5 (0x20)

    static let onlineTimeout: TimeInterval = 15

    var isOnline: Bool { isOnline(at: Date()) }
    func isOnline(at now: Date) -> Bool {
        guard let lastSeen else { return false }
        return now.timeIntervalSince(lastSeen) < Self.onlineTimeout
    }
}

enum AQLevel {
    case fresh, good, fair, poor

    var color: Color {
        switch self {
        case .fresh: return Color(red: 0.20, green: 0.78, blue: 0.35)
        case .good:  return Color(red: 0.95, green: 0.75, blue: 0.15)
        case .fair:  return Color(red: 0.96, green: 0.50, blue: 0.15)
        case .poor:  return Color(red: 0.92, green: 0.25, blue: 0.20)
        }
    }

    var dot: Color {
        switch self {
        case .fresh: return .green
        case .good:  return .yellow
        case .fair:  return .orange
        case .poor:  return .red
        }
    }

    static func co2(_ v: Int) -> AQLevel {
        if v < 800 { return .fresh }
        if v < 1000 { return .good }
        if v < 1500 { return .fair }
        return .poor
    }

    static func pm25(_ v: Int) -> AQLevel {
        if v <= 35 { return .fresh }
        if v <= 75 { return .good }
        if v <= 150 { return .fair }
        return .poor
    }

    static func pm10(_ v: Int) -> AQLevel {
        if v <= 50 { return .fresh }
        if v <= 100 { return .good }
        if v <= 250 { return .fair }
        return .poor
    }
}

enum HistoryMetric: String, CaseIterable, Identifiable {
    case co2 = "CO₂"
    case pm25 = "PM2.5"
    case pm10 = "PM10"
    case temp = "温度"
    case hum = "湿度"
    case settings = "设置"
    var id: String { rawValue }

    var unit: String {
        switch self {
        case .co2: return "ppm"
        case .pm25, .pm10: return "µg/m³"
        case .temp: return "℃"
        case .hum, .settings: return ""
        }
    }
    var color: Color {
        switch self {
        case .co2: return Color(red: 0.20, green: 0.72, blue: 0.35)
        case .pm25: return .orange
        case .pm10: return Color(red: 0.85, green: 0.55, blue: 0.20)
        case .temp: return .red
        case .hum: return .blue
        case .settings: return .secondary
        }
    }

    /// 提取当前指标的有效值；无效位（如 PM 为 nil、TH/CO₂ 无效）返回 nil，图表与统计自动跳过。
    func value(of r: AirReading) -> Double? {
        switch self {
        case .co2: return r.co2Valid ? Double(r.co2) : nil
        case .pm25: return r.pm25.map(Double.init)
        case .pm10: return r.pm10.map(Double.init)
        case .temp: return r.thValid ? r.temp : nil
        case .hum: return r.thValid ? r.hum : nil
        case .settings: return nil
        }
    }

    func validPoints(in readings: [AirReading]) -> [(date: Date, value: Double)] {
        readings.compactMap { r in
            guard let v = value(of: r) else { return nil }
            return (r.date, v)
        }
    }

    func statistics(in readings: [AirReading]) -> (current: Double?, average: Double?, max: Double?, min: Double?, count: Int) {
        let vals = readings.compactMap { value(of: $0) }
        guard !vals.isEmpty else { return (nil, nil, nil, nil, 0) }
        return (vals.last, vals.reduce(0, +) / Double(vals.count), vals.max(), vals.min(), vals.count)
    }
}

@MainActor
final class SensorStore: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var devices: [UUID: DeviceState] = [:]
    @Published var deviceOrder: [UUID] = []
    @Published private(set) var selectedDeviceID: UUID? {
        didSet { defaults.set(selectedDeviceID?.uuidString, forKey: "selected_device_id") }
    }
    @Published var btState: CBManagerState = .unknown
    @Published var sawMijiaOnly = false
    @Published var calibrating = false
    @Published var calibrationMessage: String?
    @Published private(set) var co2SettlingUntil: Date?
    private var co2SettlingDeviceID: UUID?

    /// CO₂ 校准后 1 分钟稳定期内显示“校准中”，仅作用于被校准设备
    func isCO2Settling(at now: Date) -> Bool {
        guard selectedDeviceID == co2SettlingDeviceID, let until = co2SettlingUntil else { return false }
        return now < until
    }

    func markCO2Settling(for id: UUID, at now: Date = Date()) {
        co2SettlingDeviceID = id
        co2SettlingUntil = now.addingTimeInterval(60)
    }
    @Published var historyMetric: HistoryMetric = .co2
    @Published var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled) {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    private let defaults: UserDefaults
    private var central: CBCentralManager?
    private var selectionTimer: Timer?
    private var inspectedOfflineDeviceID: UUID?
    private var targetDeviceID: UUID?
    private var calCharacteristic: CBCharacteristic?
    private var calTimeoutTimer: Timer?
    private var lastDiskSave: [UUID: Date] = [:]
    private var pendingPMStatus: [UUID: PMWorkStatus] = [:]
    private enum LocalAction { case calibrate, unbind, bind }
    private var pendingAction: LocalAction = .calibrate

    weak var otaManager: OTAManager?
    weak var historySyncManager: HistorySyncManager?

    var isSelectionLocked: Bool {
        calibrating || otaManager?.inProgress == true || historySyncManager?.inProgress == true
    }

    /// 是否有任意 BLE 独占操作（校准/绑定/OTA/历史同步）正在进行
    var isBLEBusy: Bool { isSelectionLocked }

    // 兼容现有视图的当前选中设备快捷访问
    var selectedDevice: DeviceState? {
        guard let id = selectedDeviceID else { return nil }
        return devices[id]
    }
    var latest: AirReading? { selectedDevice?.latest }
    var history: [AirReading] { selectedDevice?.history ?? [] }
    var lastUpdate: Date? { selectedDevice?.lastUpdate }
    var pmStatus: PMWorkStatus? { selectedDevice?.pmStatus }

    func bleTarget(at now: Date = Date()) -> (CBCentralManager, CBPeripheral)? {
        guard let id = selectedDeviceID else { return nil }
        return bleTarget(for: id, at: now)
    }

    func bleTarget(for id: UUID, at now: Date = Date()) -> (CBCentralManager, CBPeripheral)? {
        guard btState == .poweredOn, let central,
              let dev = devices[id], dev.isOnline(at: now),
              let peripheral = dev.peripheral else { return nil }
        return (central, peripheral)
    }

    /// 手动切换设备；显式查看离线设备时保留缓存展示，直到其恢复广播或再次切换。
    func selectDevice(_ id: UUID?, at now: Date = Date()) {
        guard !isSelectionLocked, let id, let dev = devices[id] else { return }
        selectedDeviceID = id
        inspectedOfflineDeviceID = dev.isOnline(at: now) ? nil : id
    }

    /// 选中设备以实时收到广播为准：保持当前在线设备，缺失或超时后切到最近在线的设备。
    func refreshSelection(at now: Date = Date()) {
        // 刷机/校准期间会暂停扫描，不能因广播超时切换操作目标。
        guard !isSelectionLocked else { return }

        if let inspected = inspectedOfflineDeviceID {
            if selectedDeviceID == inspected, let dev = devices[inspected], !dev.isOnline(at: now) {
                return
            }
            inspectedOfflineDeviceID = nil
        }

        if let current = selectedDeviceID, let dev = devices[current], dev.isOnline(at: now) {
            return
        }

        var best: (id: UUID, lastSeen: Date)?
        for id in deviceOrder {
            guard let dev = devices[id], let seen = dev.lastSeen, dev.isOnline(at: now) else { continue }
            if best == nil || seen > best!.lastSeen {
                best = (id, seen)
            }
        }

        if let best {
            selectedDeviceID = best.id
        } else if !deviceOrder.isEmpty,
                  selectedDeviceID == nil || devices[selectedDeviceID!] == nil {
            selectedDeviceID = deviceOrder.first
        }
    }

    func renameDevice(_ id: UUID, alias: String) {
        devices[id]?.alias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        saveAliases()
    }

    func displayName(for id: UUID) -> String {
        let a = devices[id]?.alias ?? ""
        return a.isEmpty ? defaultAlias(for: id) : a
    }

    private func defaultAlias(for id: UUID) -> String {
        let idx = (deviceOrder.firstIndex(of: id) ?? 0) + 1
        return "设备 \(idx)"
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            calibrationMessage = "设置开机启动失败"
        }
    }

    override convenience init() {
        self.init(defaults: .standard, startsServices: true)
    }

    init(defaults: UserDefaults, startsServices: Bool) {
        self.defaults = defaults
        super.init()
        if let saved = defaults.string(forKey: "selected_device_id") {
            selectedDeviceID = UUID(uuidString: saved)
        }
        if startsServices {
            central = CBCentralManager(delegate: self, queue: .main)
        }
        loadAllHistory()
        refreshSelection()
        if startsServices && !defaults.bool(forKey: "did_setup_login_item_v1") {
            defaults.set(true, forKey: "did_setup_login_item_v1")
            if SMAppService.mainApp.status != .enabled {
                try? SMAppService.mainApp.register()
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
            }
        }
        if startsServices {
            selectionTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshSelection()
                    self?.historySyncManager?.evaluateAutoSync()
                }
            }
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            self.btState = central.state
            if central.state == .poweredOn {
                central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let svcData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        let localData = svcData?[CBUUID(string: "DA1C")]
        let hasMijia = svcData?[CBUUID(string: "FE95")] != nil
        let mfrData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data

        MainActor.assumeIsolated {
            self.handleDiscovery(localData: localData, hasMijia: hasMijia, manufacturerData: mfrData,
                                 deviceID: peripheral.identifier, peripheral: peripheral)
        }
    }

    func handleDiscovery(localData: Data?, hasMijia: Bool, manufacturerData mfrData: Data?,
                         deviceID id: UUID, peripheral: CBPeripheral? = nil, at now: Date = Date()) {
        if let data = localData, data.count >= 20 {
            ingest(data, deviceID: id, peripheral: peripheral, at: now)
        } else if hasMijia, devices.isEmpty {
            sawMijiaOnly = true
        }
        // PM 扫描响应可能单独成回调或与米家广播一起到达，不依赖同回调包含 DA1C
        if let mfr = mfrData { ingestPMStatus(mfr, for: id, at: now) }
    }

    private func ingestPMStatus(_ mfr: Data, for id: UUID, at now: Date) {
        let b = [UInt8](mfr)
        guard b.count >= 10, b[0] == 0x1C, b[1] == 0xDA else { return }
        let state = b[2]
        let elapsed = Int(UInt16(b[3]) | (UInt16(b[4]) << 8))
        let remain = Int(UInt16(b[5]) | (UInt16(b[6]) << 8))
        let cycle = Int(UInt16(b[7]) | (UInt16(b[8]) << 8))

        // v1.1.9+：14B，[9].bit1 显式区分 Unix 秒 / 开机秒数，[10..13] 为派发时间戳
        var sampleTS: UInt32?
        var tsIsEpoch = false
        if b.count >= 14 {
            tsIsEpoch = (b[9] & 0x02) != 0
            sampleTS = UInt32(b[10]) | (UInt32(b[11]) << 8) | (UInt32(b[12]) << 16) | (UInt32(b[13]) << 24)
        }

        let prev = devices[id]?.pmStatus ?? pendingPMStatus[id]
        if let prev {
            if let ts = sampleTS {
                // 相同派发时间戳（且状态未变）= CoreBluetooth 重复投递的旧扫描响应，忽略
                if prev.sampleTimestamp == ts, prev.timestampIsEpoch == tsIsEpoch,
                   prev.state == state, prev.elapsedSec == elapsed {
                    return
                }
            } else if prev.sampleTimestamp == nil, prev.state == state,
                      prev.elapsedSec == elapsed, prev.remainSec == remain,
                      now.timeIntervalSince(prev.updatedAt) >= 2 {
                // 旧固件无时间戳：真实设备 elapsed 每秒递增，2s 后内容仍完全相同即为缓存副本
                return
            }
        }

        // 已校时且时间戳合理（≥2024-01-01）：直接还原真实采样时刻，容忍少量时钟偏差
        let updatedAt: Date
        if let ts = sampleTS, tsIsEpoch, ts >= 1_704_067_200 {
            updatedAt = min(Date(timeIntervalSince1970: TimeInterval(ts)), now)
        } else {
            updatedAt = now
        }

        let status = PMWorkStatus(state: state, elapsedSec: elapsed, remainSec: remain, cycleSec: cycle,
                                  updatedAt: updatedAt, sampleTimestamp: sampleTS, timestampIsEpoch: tsIsEpoch)
        if devices[id] != nil {
            devices[id]?.pmStatus = status
            pendingPMStatus.removeValue(forKey: id)
        } else {
            pendingPMStatus[id] = status
        }
    }

    func ingest(_ data: Data, deviceID id: UUID, peripheral: CBPeripheral? = nil, at now: Date = Date()) {
        let b = [UInt8](data)
        guard b.count >= 20, b[0] == 0xD1, b[1] == 0x01 else { return }

        let wasOnline = devices[id]?.isOnline(at: now) ?? false
        let historySupported = (b[16] & 0x20) != 0

        if devices[id] == nil {
            let savedAlias = defaults.dictionary(forKey: "device_aliases")?[id.uuidString] as? String
            let dev = DeviceState(id: id, peripheral: peripheral,
                                  alias: savedAlias ?? defaultAlias(for: id),
                                  history: loadHistory(for: id),
                                  lastSeen: now,
                                  historySupported: historySupported)
            devices[id] = dev
            deviceOrder.append(id)
            defaults.set(deviceOrder.map(\.uuidString), forKey: "device_order")
        }
        if let pending = pendingPMStatus.removeValue(forKey: id) {
            devices[id]?.pmStatus = pending
        }

        if let peripheral { devices[id]?.peripheral = peripheral }
        devices[id]?.lastSeen = now
        devices[id]?.historySupported = historySupported
        sawMijiaOnly = false
        refreshSelection(at: now)
        historySyncManager?.deviceDidUpdate(id: id, wasOnline: wasOnline, isOnline: true,
                                            historySupported: historySupported, at: now)

        let seq = UInt16(b[17]) | (UInt16(b[18]) << 8)
        if seq == devices[id]?.lastSeq {
            devices[id]?.lastUpdate = now
            return
        }
        devices[id]?.lastSeq = seq

        func i16(_ i: Int) -> Int16 { Int16(bitPattern: UInt16(b[i]) | (UInt16(b[i+1]) << 8)) }
        func u16(_ i: Int) -> UInt16 { UInt16(b[i]) | (UInt16(b[i+1]) << 8) }
        let pm25Raw = u16(8)
        let pm10Raw = u16(10)
        let hchoRaw = u16(12)

        let reading = AirReading(
            date: now, seq: seq,
            temp: Double(i16(2)) / 10.0,
            hum: Double(u16(4)) / 10.0,
            co2: Int(u16(6)),
            pm25: pm25Raw == 0xFFFF ? nil : Int(pm25Raw),
            pm10: pm10Raw == 0xFFFF ? nil : Int(pm10Raw),
            hcho: hchoRaw == 0xFFFF ? nil : Double(hchoRaw) / 100.0,
            battery: Int(b[14]),
            health: b[15],
            bound: (b[16] & 0x01) != 0,
            fwVersion: b.count >= 22 ? "\(b[19]).\(b[20]).\(b[21])" : nil,
            otaReady: b.count >= 22 && (b[16] & 0x04) != 0,
            bootSlot: b.count >= 22 ? Int((b[16] >> 3) & 0x03) : 0,
            historyReady: historySupported
        )
        devices[id]?.latest = reading
        devices[id]?.lastUpdate = now

        if var hist = devices[id]?.history {
            if hist.last == nil || now.timeIntervalSince(hist.last!.date) >= 5 {
                hist.append(reading)
                hist = Self.compactHistory(hist, now: now)
                devices[id]?.history = hist
                // 每 5 分钟批量落盘一次，避免频繁写 UserDefaults
                if lastDiskSave[id] == nil || now.timeIntervalSince(lastDiskSave[id]!) >= 300 {
                    lastDiskSave[id] = now
                    saveHistory(hist, for: id)
                }
            }
        }
    }

    /// 最近 2 小时保留高频点，更早的按分钟抽稀，最多保留 7 天
    static func compactHistory(_ hist: [AirReading], now: Date) -> [AirReading] {
        var out = hist
        let highResCutoff = now.addingTimeInterval(-2 * 3600)
        if out.count > 2 {
            var compacted: [AirReading] = []
            compacted.reserveCapacity(out.count)
            var lastMinute: Int?
            for p in out {
                if p.date < highResCutoff {
                    let m = Int(p.date.timeIntervalSince1970 / 60)
                    if m == lastMinute, !compacted.isEmpty { compacted[compacted.count - 1] = p }
                    else { compacted.append(p); lastMinute = m }
                } else {
                    compacted.append(p)
                }
            }
            out = compacted
        }
        let weekCutoff = now.addingTimeInterval(-7 * 24 * 3600)
        if let firstValid = out.firstIndex(where: { $0.date >= weekCutoff }) {
            if firstValid > 0 { out.removeFirst(firstValid) }
        } else {
            out.removeAll()
        }
        return out
    }

    /// 过去 10 分钟 CO₂ 变化量（当前选中设备）
    var co2Delta10m: Int? {
        guard let cur = latest, cur.co2Valid else { return nil }
        let target = cur.date.addingTimeInterval(-600)
        let hist = history.filter(\.co2Valid)
        let past = hist.filter { $0.date <= target }.last ?? hist.first
        guard let p = past, cur.date.timeIntervalSince(p.date) >= 60 else { return nil }
        return cur.co2 - p.co2
    }

    // MARK: - 历史同步游标与合并

    private func historyCursorKey(for id: UUID) -> String {
        "history_sync_seq_\(id.uuidString)"
    }

    func historyCursor(for id: UUID) -> UInt32 {
        let raw = defaults.integer(forKey: historyCursorKey(for: id))
        guard raw > 0 else { return 0 }
        return UInt32(clamping: raw)
    }

    func setHistoryCursor(_ seq: UInt32, for id: UUID) {
        defaults.set(Int(seq), forKey: historyCursorKey(for: id))
    }

    /// 合并一批已校验的固件历史记录：时间换算、范围过滤、±60 秒去重、按时间升序插入、抽稀裁剪并立即落盘、推进游标。
    @discardableResult
    func mergeHistoryRecords(_ records: [HistoryRecord], context: HistoryMergeContext,
                             for id: UUID, at now: Date = Date()) -> HistoryMergeResult {
        var result = HistoryMergeResult()
        guard !records.isEmpty else { return result }

        if devices[id] == nil {
            let savedAlias = defaults.dictionary(forKey: "device_aliases")?[id.uuidString] as? String
            devices[id] = DeviceState(id: id, peripheral: nil,
                                      alias: savedAlias ?? defaultAlias(for: id),
                                      history: loadHistory(for: id))
            deviceOrder.append(id)
            defaults.set(deviceOrder.map(\.uuidString), forKey: "device_order")
        }

        var hist = devices[id]?.history ?? []
        if !Self.isSortedByDate(hist) {
            hist.sort { $0.date < $1.date }
        }

        let currentCursor = historyCursor(for: id)
        var maxSeq = currentCursor
        let weekCutoff = now.addingTimeInterval(-7 * 24 * 3600)
        let futureCutoff = now.addingTimeInterval(5 * 60)
        var didInsert = false

        for rec in records {
            maxSeq = max(maxSeq, rec.seq)
            if currentCursor > 0 && rec.seq <= currentCursor {
                result.skippedDuplicate += 1
                continue
            }

            let date: Date
            if rec.timeValid {
                date = Date(timeIntervalSince1970: TimeInterval(rec.timestamp))
            } else if rec.seq >= context.bootFirstSeq {
                guard rec.timestamp <= context.uptimeNow else {
                    result.skippedOutOfRange += 1
                    continue
                }
                let delta = TimeInterval(context.uptimeNow - rec.timestamp)
                date = Date(timeIntervalSince1970: TimeInterval(context.epochNow) - delta)
            } else {
                // 更早开机且未校时：无法准确换算时间，跳过但仍推进游标并计数
                result.skippedOldBoot += 1
                continue
            }

            guard date >= weekCutoff, date <= futureCutoff else {
                result.skippedOutOfRange += 1
                continue
            }

            guard rec.hasAnyValidMetric else {
                result.skippedNoData += 1
                continue
            }

            let idx = Self.insertionIndex(for: date, in: hist)
            if (idx > 0 && abs(hist[idx - 1].date.timeIntervalSince(date)) < 60) ||
               (idx < hist.count && abs(hist[idx].date.timeIntervalSince(date)) < 60) {
                result.skippedDuplicate += 1
                continue
            }

            let reading = AirReading(
                date: date,
                seq: UInt16(truncatingIfNeeded: rec.seq),
                temp: rec.temp ?? 0,
                hum: rec.hum ?? 0,
                co2: rec.co2Value ?? 0,
                pm25: rec.pm25,
                pm10: rec.pm10,
                hcho: nil,
                battery: 0,
                health: rec.health,
                bound: true,
                fwVersion: nil,
                otaReady: false,
                bootSlot: 0,
                historyReady: true,
                thValid: rec.thValid && (rec.temp != nil || rec.hum != nil),
                co2Valid: rec.co2Value != nil
            )
            hist.insert(reading, at: idx)
            result.inserted += 1
            didInsert = true
        }

        result.maxSeq = maxSeq > 0 ? maxSeq : nil
        if maxSeq != currentCursor {
            setHistoryCursor(maxSeq, for: id)
        }

        if didInsert {
            hist = Self.compactHistory(hist, now: now)
            devices[id]?.history = hist
            lastDiskSave[id] = now
            saveHistory(hist, for: id)
        }
        return result
    }

    private static func isSortedByDate(_ hist: [AirReading]) -> Bool {
        guard hist.count > 1 else { return true }
        for i in 1..<hist.count where hist[i].date < hist[i - 1].date { return false }
        return true
    }

    private static func insertionIndex(for date: Date, in hist: [AirReading]) -> Int {
        var lo = 0
        var hi = hist.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if hist[mid].date < date { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    // MARK: - 进入配对模式（开启 120s 唤醒窗口，供米家 App 添加）
    func enterBindMode() {
        guard !calibrating, otaManager?.inProgress != true, historySyncManager?.inProgress != true else { return }
        guard let (c, p) = bleTarget(), let id = selectedDeviceID else {
            calibrationMessage = "未找到设备广播"
            return
        }
        targetDeviceID = id
        pendingAction = .bind
        calibrating = true
        calibrationMessage = "正在开启配对模式…"
        c.stopScan()
        c.connect(p, options: nil)
        startCalTimeout()
    }

    // MARK: - 校准与解绑（作用于当前选中设备；确认弹窗打开期间若已切走则拒绝误操作）
    func unbindMijia(for expectedDeviceID: UUID? = nil) {
        guard !calibrating, otaManager?.inProgress != true, historySyncManager?.inProgress != true else { return }
        guard expectedDeviceID == nil || selectedDeviceID == expectedDeviceID else {
            calibrationMessage = "设备已切换，请重试"
            return
        }
        guard let (c, p) = bleTarget(), let id = selectedDeviceID else {
            calibrationMessage = "未找到设备广播"
            return
        }
        targetDeviceID = id
        pendingAction = .unbind
        calibrating = true
        calibrationMessage = "正在连接设备…"
        c.stopScan()
        c.connect(p, options: nil)
        startCalTimeout()
    }

    func calibrateCO2(ppm: Int = 420, for expectedDeviceID: UUID? = nil) {
        guard !calibrating, otaManager?.inProgress != true, historySyncManager?.inProgress != true else { return }
        guard expectedDeviceID == nil || selectedDeviceID == expectedDeviceID else {
            calibrationMessage = "设备已切换，请重试"
            return
        }
        guard let (c, p) = bleTarget(), let id = selectedDeviceID else {
            calibrationMessage = "未找到设备广播"
            return
        }
        targetDeviceID = id
        pendingAction = .calibrate
        calibrating = true
        calibrationMessage = "正在连接设备…"
        c.stopScan()
        c.connect(p, options: nil)
        startCalTimeout()
    }

    private func startCalTimeout() {
        calTimeoutTimer?.invalidate()
        calTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishCalibration(message: "操作超时") }
        }
    }

    private func finishCalibration(message: String) {
        calTimeoutTimer?.invalidate()
        calTimeoutTimer = nil
        calibrating = false
        calibrationMessage = message
        if let id = targetDeviceID, let p = devices[id]?.peripheral, p.state != .disconnected {
            central?.cancelPeripheralConnection(p)
        }
        if btState == .poweredOn {
            central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            if let ota = otaManager, ota.inProgress {
                ota.centralDidConnect(peripheral)
                return
            }
            if let sync = historySyncManager, sync.inProgress {
                sync.centralDidConnect(peripheral)
                return
            }
            calibrationMessage = pendingAction == .unbind ? "正在解绑…" : "正在校准…"
            peripheral.delegate = self
            peripheral.discoverServices([CBUUID(string: "DA1C")])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            if let ota = otaManager, ota.inProgress { ota.centralDidFailToConnect(); return }
            if let sync = historySyncManager, sync.inProgress {
                sync.centralDidFailToConnect(peripheral)
                return
            }
            finishCalibration(message: "连接失败")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            if let ota = otaManager, ota.inProgress { ota.centralDidDisconnect(); return }
            if let sync = historySyncManager, sync.inProgress {
                sync.centralDidDisconnect(peripheral)
                return
            }
            if calibrating { finishCalibration(message: "连接已断开") }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let svc = peripheral.services?.first(where: { $0.uuid == CBUUID(string: "DA1C") }) else {
            MainActor.assumeIsolated { finishCalibration(message: "固件不支持该操作") }
            return
        }
        peripheral.discoverCharacteristics([CBUUID(string: "DA1D")], for: svc)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chr = service.characteristics?.first(where: { $0.uuid == CBUUID(string: "DA1D") }) else {
            MainActor.assumeIsolated { finishCalibration(message: "未找到操作特征值") }
            return
        }
        MainActor.assumeIsolated {
            calCharacteristic = chr
            peripheral.setNotifyValue(true, for: chr)
            if pendingAction == .unbind {
                peripheral.writeValue(Data([0xDE, 0xAD, 0xBE, 0xEF]), for: chr, type: .withResponse)
            } else if pendingAction == .bind {
                peripheral.writeValue(Data([0xB1, 0x01]), for: chr, type: .withResponse)
            } else {
                let ppm: UInt16 = 420
                peripheral.writeValue(Data([UInt8(ppm >> 8), UInt8(ppm & 0xFF)]), for: chr, type: .withResponse)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, data.count >= 2 else { return }
        let b = [UInt8](data)
        guard b[0] == 0xA5 else { return }
        MainActor.assumeIsolated {
            if b[1] == 1 {
                if let id = targetDeviceID { markCO2Settling(for: id) }
                finishCalibration(message: "校准已下发，约 1 分钟后生效")
            } else if b[1] == 2 {
                if let id = targetDeviceID, let r = devices[id]?.latest {
                    devices[id]?.latest = AirReading(date: r.date, seq: r.seq, temp: r.temp, hum: r.hum,
                                                     co2: r.co2, pm25: r.pm25, pm10: r.pm10, hcho: r.hcho,
                                                     battery: r.battery, health: r.health, bound: false, fwVersion: r.fwVersion,
                                                     otaReady: r.otaReady, bootSlot: r.bootSlot,
                                                     historyReady: r.historyReady, thValid: r.thValid, co2Valid: r.co2Valid)
                    devices[id]?.lastSeq = nil
                }
                finishCalibration(message: "绑定已清除，重启中")
            } else if b[1] == 3 {
                finishCalibration(message: "已进入配对模式 (120s)")
            } else {
                finishCalibration(message: "操作失败")
            }
        }
    }

    // MARK: - 持久化（备注名 + 各设备独立历史）
    private func saveAliases() {
        var map = defaults.dictionary(forKey: "device_aliases") as? [String: String] ?? [:]
        for (id, dev) in devices { map[id.uuidString] = dev.alias }
        defaults.set(map, forKey: "device_aliases")
    }

    func saveHistory(_ hist: [AirReading], for id: UUID) {
        let sample: [[String: Any]] = hist.map { r in
            var d: [String: Any] = ["t": r.date.timeIntervalSince1970]
            if r.thValid {
                d["temp"] = r.temp
                d["hum"] = r.hum
            } else {
                d["th_valid"] = false
            }
            if r.co2Valid {
                d["co2"] = r.co2
            } else {
                d["co2_valid"] = false
            }
            if let pm25 = r.pm25 { d["pm25"] = pm25 }
            if let pm10 = r.pm10 { d["pm10"] = pm10 }
            return d
        }
        defaults.set(sample, forKey: "air_history_\(id.uuidString)")
    }

    private func loadHistory(for id: UUID) -> [AirReading] {
        guard let arr = defaults.array(forKey: "air_history_\(id.uuidString)") as? [[String: Any]] else { return [] }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        return arr.compactMap { d in
            guard let ts = d["t"] as? TimeInterval else { return nil }
            let date = Date(timeIntervalSince1970: ts)
            guard date >= cutoff else { return nil }
            let thValid = (d["th_valid"] as? Bool) ?? (d["temp"] != nil && d["hum"] != nil)
            let co2Valid = (d["co2_valid"] as? Bool) ?? (d["co2"] != nil)
            return AirReading(date: date, seq: 0,
                              temp: d["temp"] as? Double ?? 0, hum: d["hum"] as? Double ?? 0,
                              co2: d["co2"] as? Int ?? 0,
                              pm25: Self.sanitizePM(d["pm25"] as? Int),
                              pm10: Self.sanitizePM(d["pm10"] as? Int),
                              hcho: nil, battery: 90, health: 7, bound: true, fwVersion: nil, otaReady: false, bootSlot: 0,
                              thValid: thValid, co2Valid: co2Valid)
        }.sorted { $0.date < $1.date }
    }

    private static func sanitizePM(_ v: Int?) -> Int? {
        guard let v, v >= 0, v != 0xFFFF else { return nil }
        return v
    }

    /// 启动时恢复所有已知设备为离线状态，保留备注和历史，不伪造实时读数或固件状态。
    private func loadAllHistory() {
        let aliases = defaults.dictionary(forKey: "device_aliases") as? [String: String] ?? [:]
        let savedOrder = (defaults.stringArray(forKey: "device_order") ?? []).compactMap { UUID(uuidString: $0) }
        var ids = Set(savedOrder)
        for key in aliases.keys {
            if let id = UUID(uuidString: key) { ids.insert(id) }
        }
        let historyPrefix = "air_history_"
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(historyPrefix) {
            if let id = UUID(uuidString: String(key.dropFirst(historyPrefix.count))) { ids.insert(id) }
        }

        var ordered: [UUID] = []
        var seen = Set<UUID>()
        for id in savedOrder + ids.sorted(by: { $0.uuidString < $1.uuidString }) where seen.insert(id).inserted {
            ordered.append(id)
        }

        for id in ordered {
            deviceOrder.append(id)
            let hist = loadHistory(for: id)
            devices[id] = DeviceState(id: id, peripheral: nil,
                                      alias: aliases[id.uuidString] ?? defaultAlias(for: id),
                                      latest: nil, history: hist,
                                      lastUpdate: hist.last?.date, lastSeen: nil)
        }
    }
}
