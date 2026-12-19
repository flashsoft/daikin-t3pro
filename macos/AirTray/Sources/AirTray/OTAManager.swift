import Foundation
import CoreBluetooth
import SwiftUI

@MainActor
final class OTAManager: NSObject, ObservableObject, CBPeripheralDelegate {
    @Published var inProgress = false
    @Published var progress: Double = 0
    @Published var statusText: String?

    /// 由 AppDelegate 注入：校准或历史同步占用蓝牙时返回 true，避免 OTA 收尾误重启扫描
    var busyCheck: (() -> Bool)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var otaChar: CBCharacteristic?

    private var firmware = Data()
    private var totalBytes = 0
    private var nextSeq: UInt16 = 0
    private var awaitingAck = false
    private var retryCount = 0
    private var ackTimer: Timer?
    private var crc32: UInt32 = 0

    private var chunkSize = 160
    private let ackEvery: UInt16 = 4

    /// 由 SensorStore 的 CBCentralManagerDelegate 转发连接事件
    func centralDidConnect(_ p: CBPeripheral) {
        guard inProgress else { return }
        p.delegate = self
        p.discoverServices([CBUUID(string: "DA1C")])
        statusText = "已连接，正在发现 OTA 服务…"
    }

    func centralDidFailToConnect() {
        if inProgress { fail("连接设备失败，请靠近后重试") }
    }

    func centralDidDisconnect() {
        if inProgress { fail("刷机过程中连接断开") }
    }

    func start(central: CBCentralManager, peripheral: CBPeripheral, fileURL: URL) {
        guard !inProgress else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            guard data.count > 1024, data.count <= 0x180000 else {
                statusText = "❌ 固件大小异常（需 1KB ~ 1.5MB）"
                return
            }
            // ESP 镜像首字节应为 0xE9
            guard data.first == 0xE9 else {
                statusText = "❌ 不是有效的 ESP32 固件（缺少 0xE9 镜像头）"
                return
            }
            firmware = data
            totalBytes = data.count
            crc32 = Self.crc32(data)
        } catch {
            statusText = "❌ 读取固件失败：\(error.localizedDescription)"
            return
        }

        self.central = central
        self.peripheral = peripheral
        inProgress = true
        progress = 0
        nextSeq = 0
        retryCount = 0
        statusText = "正在连接设备准备刷机…"
        central.stopScan()
        central.connect(peripheral, options: nil)

        // 总超时保护（5 分钟）
        ackTimer?.invalidate()
        ackTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.fail("刷机总超时，已中止") }
        }
    }

    func cancel() {
        send(Data([0x04]))
        cleanup(message: "已取消刷机")
    }

    private func cleanup(message: String) {
        ackTimer?.invalidate()
        ackTimer = nil
        inProgress = false
        statusText = message
        if let p = peripheral, p.state != .disconnected {
            central?.cancelPeripheralConnection(p)
        }
        // 延迟恢复扫描
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, let c = self.central, c.state == .poweredOn else { return }
            guard self.busyCheck?() != true else { return }
            c.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        }
    }

    private func fail(_ msg: String) {
        send(Data([0x04]))
        cleanup(message: "❌ \(msg)")
    }

    private func send(_ data: Data) {
        guard let p = peripheral, let c = otaChar, p.state == .connected else { return }
        p.writeValue(data, for: c, type: .withoutResponse)
    }

    private func sendWindow() {
        guard inProgress else { return }
        let offset = Int(nextSeq) * chunkSize
        guard offset < totalBytes else {
            send(Data([0x03]))
            statusText = "正在校验并写入启动分区…"
            resetAckTimer(timeout: 10) { [weak self] in self?.fail("校验应答超时") }
            return
        }
        awaitingAck = true
        statusText = String(format: "正在刷写固件… %d%% (%d/%d KB)",
                            Int(progress * 100), offset / 1024, totalBytes / 1024)

        let endSeq = min(nextSeq + ackEvery, UInt16((totalBytes + chunkSize - 1) / chunkSize))
        for seq in nextSeq..<endSeq {
            let start = Int(seq) * chunkSize
            let end = min(start + chunkSize, totalBytes)
            var pkt = Data([0x02, UInt8(seq & 0xFF), UInt8(seq >> 8)])
            pkt.append(firmware[start..<end])
            send(pkt)
        }
        resetAckTimer(timeout: 5.0) { [weak self] in
            guard let self = self, self.inProgress else { return }
            self.retryCount += 1
            if self.retryCount > 5 {
                self.fail("设备应答超时，请靠近后重试")
            } else {
                self.sendWindow() // 重发当前窗口
            }
        }
    }

    private func resetAckTimer(timeout: TimeInterval, onTimeout: @escaping () -> Void) {
        ackTimer?.invalidate()
        ackTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { _ in onTimeout() }
    }

    // MARK: - CBPeripheralDelegate
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let svc = peripheral.services?.first(where: { $0.uuid == CBUUID(string: "DA1C") }) else {
            Task { @MainActor in self.fail("设备不支持 OTA，请先通过串口刷入带 OTA 的固件") }
            return
        }
        peripheral.discoverCharacteristics([CBUUID(string: "DA1F")], for: svc)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chr = service.characteristics?.first(where: { $0.uuid == CBUUID(string: "DA1F") }) else {
            Task { @MainActor in self.fail("未找到 OTA 特征值 (0xDA1F)") }
            return
        }
        Task { @MainActor in
            self.otaChar = chr
            // 根据系统协商的 MTU 动态调整单包大小（留 3 字节 ATT 头 + 3 字节协议头）
            let maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
            self.chunkSize = max(20, min(160, maxWrite - 3))
            peripheral.setNotifyValue(true, for: chr)
            // 发送 BEGIN: [0x01][total_u32][crc32_u32]
            var pkt = Data([0x01])
            var total = UInt32(self.totalBytes).littleEndian
            var crc = self.crc32.littleEndian
            pkt.append(Data(bytes: &total, count: 4))
            pkt.append(Data(bytes: &crc, count: 4))
            self.send(pkt)
            self.statusText = "正在初始化 OTA 分区…"
            self.resetAckTimer(timeout: 5.0) { [weak self] in
                self?.fail("初始化超时")
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {}

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, data.count >= 2 else { return }
        let b = [UInt8](data)
        Task { @MainActor in
            self.ackTimer?.invalidate()
            switch b[0] {
            case 0x01: // BEGIN 应答
                guard b[1] == 0 else { self.fail("无法开启 OTA 分区"); return }
                self.retryCount = 0
                self.sendWindow()
            case 0x02: // DATA 窗口 ACK
                guard b.count >= 4 else { return }
                let ackSeq = UInt16(b[1]) | (UInt16(b[2]) << 8)
                let st = b[3]
                if st == 0 || st == 2 {
                    self.nextSeq = ackSeq
                    self.retryCount = 0
                    self.progress = min(1.0, Double(Int(ackSeq) * self.chunkSize) / Double(self.totalBytes))
                    self.sendWindow()
                } else {
                    self.fail("写入 Flash 失败 (code=\(st))")
                }
            case 0x03: // END 应答
                if b[1] == 0 {
                    self.progress = 1.0
                    self.cleanup(message: "✅ 固件刷写成功！设备正在重启进入新固件")
                } else {
                    self.fail("固件镜像校验失败 (code=\(b[1]))")
                }
            default:
                break
            }
        }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : (crc >> 1)
            }
        }
        return ~crc
    }
}
