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
    let pm25: Int          // µg/m³
    let pm10: Int          // µg/m³
    let hcho: Double?      // mg/m³ (nil = 无模块)
    let battery: Int       // %
    let health: UInt8      // bit0 TH, bit1 CO2, bit2 PM, bit3 HCHO
    let bound: Bool
    let fwVersion: String? // 固件版本，如 "1.1.7"
    let otaReady: Bool     // 是否存在可用备用 OTA 分区（v1.1.7 起上报）
    let bootSlot: Int      // 0=其他/factory, 1=ota_0, 2=ota_1

    var bootSlotName: String {
        switch bootSlot { case 1: return "ota_0"; case 2: return "ota_1"; default: return "factory" }
    }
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

    func liveRemain(at now: Date) -> Int {
        max(0, remainSec - Int(now.timeIntervalSince(updatedAt)))
    }
    func liveElapsed(at now: Date) -> Int {
        elapsedSec + Int(now.timeIntervalSince(updatedAt))
    }
}

struct DeviceState: Identifiable {
    let id: UUID                  // CBPeripheral.identifier
    var peripheral: CBPeripheral
    var alias: String             // 用户备注名
    var latest: AirReading?
    var history: [AirReading] = []
    var lastUpdate: Date?
    var lastSeen: Date = Date()
    var lastSeq: UInt16?
    var pmStatus: PMWorkStatus?

    var isOnline: Bool { Date().timeIntervalSince(lastSeen) < 15 }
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
}

@MainActor
final class SensorStore: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var devices: [UUID: DeviceState] = [:]
    @Published var deviceOrder: [UUID] = []
    @Published var selectedDeviceID: UUID? {
        didSet { UserDefaults.standard.set(selectedDeviceID?.uuidString, forKey: "selected_device_id") }
    }
    @Published var btState: CBManagerState = .unknown
    @Published var sawMijiaOnly = false
    @Published var calibrating = false
    @Published var calibrationMessage: String?
    @Published var co2SettlingUntil: Date?

    /// CO₂ 校准后 1 分钟稳定期内显示“校准中”，不展示旧读数
    func isCO2Settling(at now: Date) -> Bool {
        guard let until = co2SettlingUntil else { return false }
        return now < until
    }
    @Published var historyMetric: HistoryMetric = .co2
    @Published var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled) {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    private var central: CBCentralManager!
    private var targetDeviceID: UUID?
    private var calCharacteristic: CBCharacteristic?
    private var calTimeoutTimer: Timer?
    private var lastDiskSave: [UUID: Date] = [:]
    private enum LocalAction { case calibrate, unbind, bind }
    private var pendingAction: LocalAction = .calibrate

    weak var otaManager: OTAManager?

    // 兼容现有视图的当前选中设备快捷访问
    var selectedDevice: DeviceState? {
        guard let id = selectedDeviceID else { return nil }
        return devices[id]
    }
    var latest: AirReading? { selectedDevice?.latest }
    var history: [AirReading] { selectedDevice?.history ?? [] }
    var lastUpdate: Date? { selectedDevice?.lastUpdate }
    var pmStatus: PMWorkStatus? { selectedDevice?.pmStatus }

    func bleTarget() -> (CBCentralManager, CBPeripheral)? {
        guard btState == .poweredOn, let id = selectedDeviceID, let dev = devices[id] else { return nil }
        return (central, dev.peripheral)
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

    override init() {
        super.init()
        if let saved = UserDefaults.standard.string(forKey: "selected_device_id") {
            selectedDeviceID = UUID(uuidString: saved)
        }
        central = CBCentralManager(delegate: self, queue: .main)
        loadAliases()
        loadAllHistory()
        if !UserDefaults.standard.bool(forKey: "did_setup_login_item_v1") {
            UserDefaults.standard.set(true, forKey: "did_setup_login_item_v1")
            if SMAppService.mainApp.status != .enabled {
                try? SMAppService.mainApp.register()
                launchAtLogin = (SMAppService.mainApp.status == .enabled)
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
        guard let svcData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] else { return }
        let localData = svcData[CBUUID(string: "DA1C")]
        let hasMijia = svcData[CBUUID(string: "FE95")] != nil

        let mfrData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data

        MainActor.assumeIsolated {
            if let data = localData, data.count >= 20 {
                self.ingest(data, from: peripheral)
                if let mfr = mfrData { self.ingestPMStatus(mfr, for: peripheral.identifier) }
            } else if hasMijia, self.devices.isEmpty {
                self.sawMijiaOnly = true
            }
        }
    }

    private func ingestPMStatus(_ mfr: Data, for id: UUID) {
        let b = [UInt8](mfr)
        guard b.count >= 10, b[0] == 0x1C, b[1] == 0xDA, devices[id] != nil else { return }
        let elapsed = Int(UInt16(b[3]) | (UInt16(b[4]) << 8))
        let remain = Int(UInt16(b[5]) | (UInt16(b[6]) << 8))
        let cycle = Int(UInt16(b[7]) | (UInt16(b[8]) << 8))
        devices[id]?.pmStatus = PMWorkStatus(state: b[2], elapsedSec: elapsed,
                                             remainSec: remain, cycleSec: cycle, updatedAt: Date())
    }

    private func ingest(_ data: Data, from peripheral: CBPeripheral) {
        let b = [UInt8](data)
        guard b.count >= 20, b[0] == 0xD1, b[1] == 0x01 else { return }
        let id = peripheral.identifier
        let now = Date()

        if devices[id] == nil {
            let savedAlias = UserDefaults.standard.dictionary(forKey: "device_aliases")?[id.uuidString] as? String
            let dev = DeviceState(id: id, peripheral: peripheral,
                                  alias: savedAlias ?? defaultAlias(for: id),
                                  history: loadHistory(for: id))
            devices[id] = dev
            deviceOrder.append(id)
            if selectedDeviceID == nil { selectedDeviceID = id }
        }

        devices[id]?.peripheral = peripheral
        devices[id]?.lastSeen = now
        sawMijiaOnly = false

        let seq = UInt16(b[17]) | (UInt16(b[18]) << 8)
        if seq == devices[id]?.lastSeq {
            devices[id]?.lastUpdate = now
            return
        }
        devices[id]?.lastSeq = seq

        func i16(_ i: Int) -> Int16 { Int16(bitPattern: UInt16(b[i]) | (UInt16(b[i+1]) << 8)) }
        func u16(_ i: Int) -> UInt16 { UInt16(b[i]) | (UInt16(b[i+1]) << 8) }
        let hchoRaw = u16(12)

        let reading = AirReading(
            date: now, seq: seq,
            temp: Double(i16(2)) / 10.0,
            hum: Double(u16(4)) / 10.0,
            co2: Int(u16(6)),
            pm25: Int(u16(8)),
            pm10: Int(u16(10)),
            hcho: hchoRaw == 0xFFFF ? nil : Double(hchoRaw) / 100.0,
            battery: Int(b[14]),
            health: b[15],
            bound: (b[16] & 0x01) != 0,
            fwVersion: b.count >= 22 ? "\(b[19]).\(b[20]).\(b[21])" : nil,
            otaReady: b.count >= 22 && (b[16] & 0x04) != 0,
            bootSlot: b.count >= 22 ? Int((b[16] >> 3) & 0x03) : 0
        )
        devices[id]?.latest = reading
        devices[id]?.lastUpdate = now

        if var hist = devices[id]?.history {
            if hist.last == nil || now.timeIntervalSince(hist.last!.date) >= 5 {
                hist.append(reading)
                // 最近 2 小时保留高频点，更早的按分钟抽稀，最多保留 7 天
                let highResCutoff = now.addingTimeInterval(-2 * 3600)
                if hist.count > 2 {
                    var compacted: [AirReading] = []
                    compacted.reserveCapacity(hist.count)
                    var lastMinute: Int?
                    for p in hist {
                        if p.date < highResCutoff {
                            let m = Int(p.date.timeIntervalSince1970 / 60)
                            if m == lastMinute { compacted[compacted.count - 1] = p }
                            else { compacted.append(p); lastMinute = m }
                        } else {
                            compacted.append(p)
                        }
                    }
                    hist = compacted
                }
                let weekCutoff = now.addingTimeInterval(-7 * 24 * 3600)
                if let firstValid = hist.firstIndex(where: { $0.date >= weekCutoff }), firstValid > 0 {
                    hist.removeFirst(firstValid)
                }
                devices[id]?.history = hist
                // 每 5 分钟批量落盘一次，避免频繁写 UserDefaults
                if lastDiskSave[id] == nil || now.timeIntervalSince(lastDiskSave[id]!) >= 300 {
                    lastDiskSave[id] = now
                    saveHistory(hist, for: id)
                }
            }
        }
    }

    /// 过去 10 分钟 CO₂ 变化量（当前选中设备）
    var co2Delta10m: Int? {
        guard let cur = latest else { return nil }
        let target = cur.date.addingTimeInterval(-600)
        let hist = history
        let past = hist.filter { $0.date <= target }.last ?? hist.first
        guard let p = past, cur.date.timeIntervalSince(p.date) >= 60 else { return nil }
        return cur.co2 - p.co2
    }

    // MARK: - 进入配对模式（开启 120s 唤醒窗口，供米家 App 添加）
    func enterBindMode() {
        guard !calibrating, otaManager?.inProgress != true else { return }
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

    // MARK: - 校准与解绑（作用于当前选中设备）
    func unbindMijia() {
        guard !calibrating, otaManager?.inProgress != true else { return }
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

    func calibrateCO2(ppm: Int = 420) {
        guard !calibrating, otaManager?.inProgress != true else { return }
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
            central.cancelPeripheralConnection(p)
        }
        if btState == .poweredOn {
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            if let ota = otaManager, ota.inProgress {
                ota.centralDidConnect(peripheral)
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
            finishCalibration(message: "连接失败")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            if let ota = otaManager, ota.inProgress { ota.centralDidDisconnect(); return }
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
                co2SettlingUntil = Date().addingTimeInterval(60)
                finishCalibration(message: "校准已下发，约 1 分钟后生效")
            } else if b[1] == 2 {
                if let id = targetDeviceID, let r = devices[id]?.latest {
                    devices[id]?.latest = AirReading(date: r.date, seq: r.seq, temp: r.temp, hum: r.hum,
                                                     co2: r.co2, pm25: r.pm25, pm10: r.pm10, hcho: r.hcho,
                                                     battery: r.battery, health: r.health, bound: false, fwVersion: r.fwVersion,
                                                     otaReady: r.otaReady, bootSlot: r.bootSlot)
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
        var map = UserDefaults.standard.dictionary(forKey: "device_aliases") as? [String: String] ?? [:]
        for (id, dev) in devices { map[id.uuidString] = dev.alias }
        UserDefaults.standard.set(map, forKey: "device_aliases")
    }

    private func loadAliases() {
        let map = UserDefaults.standard.dictionary(forKey: "device_aliases") as? [String: String] ?? [:]
        for (key, alias) in map {
            if let id = UUID(uuidString: key), var dev = devices[id] {
                dev.alias = alias
                devices[id] = dev
            }
        }
    }

    private func saveHistory(_ hist: [AirReading], for id: UUID) {
        let sample = hist.map { [
            "t": $0.date.timeIntervalSince1970,
            "temp": $0.temp, "hum": $0.hum, "co2": $0.co2,
            "pm25": $0.pm25, "pm10": $0.pm10
        ] }
        UserDefaults.standard.set(sample, forKey: "air_history_\(id.uuidString)")
    }

    private func loadHistory(for id: UUID) -> [AirReading] {
        guard let arr = UserDefaults.standard.array(forKey: "air_history_\(id.uuidString)") as? [[String: Any]] else { return [] }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        return arr.compactMap { d in
            guard let ts = d["t"] as? TimeInterval else { return nil }
            let date = Date(timeIntervalSince1970: ts)
            guard date >= cutoff else { return nil }
            return AirReading(date: date, seq: 0,
                              temp: d["temp"] as? Double ?? 0, hum: d["hum"] as? Double ?? 0,
                              co2: d["co2"] as? Int ?? 0, pm25: d["pm25"] as? Int ?? 0, pm10: d["pm10"] as? Int ?? 0,
                              hcho: nil, battery: 90, health: 7, bound: true, fwVersion: nil, otaReady: false, bootSlot: 0)
        }
    }

    private func loadAllHistory() {}
}
