import Foundation
import CoreBluetooth
import SwiftUI

/// 抽象 0xDA20 链路，便于单元测试无硬件驱动完整同步状态机
@MainActor
protocol HistorySyncLink: AnyObject {
    func write(_ data: Data, withResponse: Bool)
    func disconnect(sendAbort: Bool)
}

struct HistorySyncDeviceState: Equatable {
    enum Phase: Equatable {
        case unsupported
        case idle
        case queued
        case syncing
        case failed
    }

    var phase: Phase = .unsupported
    var receivedCount: Int = 0
    var totalCount: Int = 0
    var lastSyncAt: Date?
    var lastAddedCount: Int = 0
    var errorMessage: String?

    var progress: Double? {
        guard phase == .syncing, totalCount > 0 else { return nil }
        return min(1.0, Double(receivedCount) / Double(totalCount))
    }
}

@MainActor
final class HistorySyncManager: NSObject, ObservableObject, CBPeripheralDelegate {
    nonisolated static let serviceUUID = CBUUID(string: "DA1C")
    nonisolated static let characteristicUUID = CBUUID(string: "DA20")
    static let periodicInterval: TimeInterval = 10 * 60
    static let failureCooldown: TimeInterval = 60
    static let ackWindowSize: UInt16 = 4
    static let maxBatchesPerConnection = 3

    @Published private(set) var inProgress = false
    @Published private(set) var activeDeviceID: UUID?
    @Published private(set) var deviceStates: [UUID: HistorySyncDeviceState] = [:]

    /// 测试注入链路；生产环境为 nil，走 CoreBluetooth
    var linkProvider: ((UUID) -> HistorySyncLink?)?
    var nowProvider: () -> Date = { Date() }
    var timeoutInterval: TimeInterval = 10.0

    private weak var store: SensorStore?

    private enum SessionStep {
        case idle
        case connecting
        case discovering
        case awaitingTimeSync
        case awaitingHeader
        case receivingData
    }

    private var step: SessionStep = .idle
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var syncChar: CBCharacteristic?
    private var mockLink: HistorySyncLink?
    private var timeoutTimer: Timer?

    private var header: HistoryHeader?
    private var expectedPacketSeq: UInt16 = 0
    private var receivedRecords: Int = 0
    private var insertedRecords: Int = 0
    private var pendingWindowRecords: [HistoryRecord] = []
    private var batchesCompleted = 0
    private var didRetryCursorReset = false

    private var pendingQueue: [UUID] = []
    private var lastOnlineState: [UUID: Bool] = [:]
    private var initialSyncScheduled: Set<UUID> = []
    private var lastSuccessAt: [UUID: Date] = [:]
    private var cooldownUntil: [UUID: Date] = [:]

    func attach(store: SensorStore) {
        self.store = store
        store.historySyncManager = self
    }

    func state(for id: UUID?) -> HistorySyncDeviceState {
        guard let id else { return HistorySyncDeviceState(phase: .unsupported) }
        if let st = deviceStates[id] { return st }
        let supported = store?.devices[id]?.historySupported == true
        return HistorySyncDeviceState(phase: supported ? .idle : .unsupported)
    }

    var activeState: HistorySyncDeviceState? {
        guard let id = activeDeviceID else { return nil }
        return deviceStates[id]
    }

    // MARK: - 自动调度与手动触发

    /// 由 SensorStore.ingest 在每次收到合法广播时调用（含 seq 未变的广播，确保离线恢复能及时感知）。
    func deviceDidUpdate(id: UUID, wasOnline: Bool, isOnline: Bool, historySupported: Bool, at now: Date) {
        // wasOnline 由 SensorStore 在刷新 lastSeen 前按 15s 超时精确计算；
        // 结合 lastOnlineState（由周期巡检维护），任一路径观测到离线即视为从离线恢复。
        let prevOnline = isOnline ? ((lastOnlineState[id] ?? true) && wasOnline) : (lastOnlineState[id] ?? wasOnline)
        lastOnlineState[id] = isOnline

        if !historySupported {
            pendingQueue.removeAll { $0 == id }
            var st = deviceStates[id] ?? HistorySyncDeviceState()
            if st.phase != .syncing { st.phase = .unsupported }
            deviceStates[id] = st
            return
        }

        var st = deviceStates[id] ?? HistorySyncDeviceState()
        if st.phase == .unsupported { st.phase = .idle }
        deviceStates[id] = st

        guard isOnline, id != activeDeviceID, !pendingQueue.contains(id) else { return }

        if let until = cooldownUntil[id], now < until { return }

        let isFirstSinceLaunch = !initialSyncScheduled.contains(id)
        // 同步会暂停扫描，大同步或信号边缘抖动后 60s 内不因“恢复在线”立刻重复建连
        let recentlySucceeded = lastSuccessAt[id].map { now.timeIntervalSince($0) < Self.failureCooldown } ?? false
        let recoveredOnline = !prevOnline && !recentlySucceeded
        let periodicDue: Bool
        if let last = lastSuccessAt[id] {
            periodicDue = now.timeIntervalSince(last) >= Self.periodicInterval
        } else {
            // 首次失败后冷却结束，或从未成功同步过时需要补同步
            periodicDue = true
        }

        if isFirstSinceLaunch || recoveredOnline || periodicDue {
            enqueue(id, at: now)
        }
    }

    /// 周期检查（由 SensorStore 1s 定时器驱动）：处理离线恢复、10 分钟补同步、60 秒失败冷却重试及忙后出队。
    func evaluateAutoSync(at now: Date? = nil) {
        let current = now ?? nowProvider()
        guard let store else { return }
        for id in store.deviceOrder {
            guard let dev = store.devices[id] else { continue }
            deviceDidUpdate(id: id,
                            wasOnline: lastOnlineState[id] ?? false,
                            isOnline: dev.isOnline(at: current),
                            historySupported: dev.historySupported,
                            at: current)
        }
        pumpQueue(at: current)
    }

    func canManualSync(for id: UUID?, at now: Date? = nil) -> Bool {
        let current = now ?? nowProvider()
        guard let id, let store, let dev = store.devices[id] else { return false }
        guard dev.historySupported, dev.isOnline(at: current) else { return false }
        guard !store.calibrating, store.otaManager?.inProgress != true, !inProgress else { return false }
        if linkProvider == nil {
            return store.bleTarget(for: id, at: current) != nil
        }
        return true
    }

    func syncNow(for id: UUID, at now: Date? = nil) {
        let current = now ?? nowProvider()
        guard canManualSync(for: id, at: current) else { return }
        cooldownUntil[id] = nil
        initialSyncScheduled.insert(id)
        enqueue(id, force: true, at: current)
    }

    func cancel() {
        guard inProgress, let id = activeDeviceID else { return }
        var st = deviceStates[id] ?? HistorySyncDeviceState()
        st.phase = .idle
        st.errorMessage = nil
        deviceStates[id] = st
        cooldownUntil[id] = nowProvider().addingTimeInterval(Self.failureCooldown)
        cleanup(sendAbort: true, at: nowProvider())
    }

    private func enqueue(_ id: UUID, force: Bool = false, at now: Date) {
        guard id != activeDeviceID, !pendingQueue.contains(id) else { return }
        if !force, let until = cooldownUntil[id], now < until { return }
        pendingQueue.append(id)
        var st = deviceStates[id] ?? HistorySyncDeviceState()
        if st.phase != .syncing { st.phase = .queued }
        deviceStates[id] = st
        pumpQueue(at: now)
    }

    private func pumpQueue(at now: Date) {
        guard !inProgress, let store else { return }
        guard !store.calibrating, store.otaManager?.inProgress != true else { return }

        while !pendingQueue.isEmpty {
            let id = pendingQueue.removeFirst()
            guard let dev = store.devices[id], dev.historySupported else { continue }
            if let until = cooldownUntil[id], now < until { continue }
            guard dev.isOnline(at: now) else {
                var st = deviceStates[id] ?? HistorySyncDeviceState()
                if st.phase == .queued { st.phase = .idle }
                deviceStates[id] = st
                continue
            }
            if startSync(for: id, at: now) { return }
            // 蓝牙暂不可用等导致无法发起连接：复位排队状态并短暂冷却，避免卡在“排队中”
            var st = deviceStates[id] ?? HistorySyncDeviceState()
            if st.phase == .queued { st.phase = .idle }
            deviceStates[id] = st
            cooldownUntil[id] = now.addingTimeInterval(Self.failureCooldown)
        }
    }

    // MARK: - 同步会话生命周期

    private func startSync(for id: UUID, at now: Date) -> Bool {
        guard let store else { return false }

        if let linkProvider {
            guard let link = linkProvider(id) else { return false }
            mockLink = link
            beginSession(for: id)
            beginTimeSync()
            return true
        }

        guard let (central, peripheral) = store.bleTarget(for: id, at: now) else {
            return false
        }
        self.central = central
        self.peripheral = peripheral
        beginSession(for: id)
        step = .connecting
        central.stopScan()
        central.connect(peripheral, options: nil)
        return true
    }

    private func beginSession(for id: UUID) {
        inProgress = true
        activeDeviceID = id
        step = .discovering
        header = nil
        expectedPacketSeq = 0
        receivedRecords = 0
        insertedRecords = 0
        pendingWindowRecords.removeAll()
        batchesCompleted = 0
        didRetryCursorReset = false
        initialSyncScheduled.insert(id)

        var st = deviceStates[id] ?? HistorySyncDeviceState()
        st.phase = .syncing
        st.receivedCount = 0
        st.totalCount = 0
        st.errorMessage = nil
        deviceStates[id] = st

        resetTimeout()
    }

    private func beginTimeSync() {
        guard inProgress else { return }
        step = .awaitingTimeSync
        let epoch = UInt32(max(0, nowProvider().timeIntervalSince1970))
        write(HistorySyncCommand.timeSync(epoch: epoch), withResponse: true)
        resetTimeout()
    }

    private func sendReadHistory(sinceSeq: UInt32) {
        step = .awaitingHeader
        header = nil
        expectedPacketSeq = 0
        receivedRecords = 0
        pendingWindowRecords.removeAll()
        write(HistorySyncCommand.readHistory(sinceSeq: sinceSeq,
                                             maxCount: HistorySyncCommand.maxRecordsPerRequest),
              withResponse: true)
        resetTimeout()
    }

    /// 缺口超过 7 天（1008 条）时，更旧的记录已超出 Mac 保留期，直接用 since_seq=0 取最新 1008 条。
    private func nextSinceSeq(after cursor: UInt32, latestSeq: UInt32) -> UInt32 {
        let maxCount = UInt32(HistorySyncCommand.maxRecordsPerRequest)
        if cursor == 0 || (latestSeq > cursor && latestSeq - cursor >= maxCount) {
            return 0
        }
        return cursor == UInt32.max ? UInt32.max : cursor + 1
    }

    /// 按窗口（4 包或末包）在回 ACK 前一次性合并并落盘，避免每包在主线程全量重写历史。
    private func flushPendingWindow(for id: UUID, context: HistoryMergeContext) {
        guard !pendingWindowRecords.isEmpty else { return }
        let batch = pendingWindowRecords
        pendingWindowRecords.removeAll(keepingCapacity: true)
        if let store {
            let merge = store.mergeHistoryRecords(batch, context: context, for: id, at: nowProvider())
            insertedRecords += merge.inserted
        }
    }

    /// 处理来自 0xDA20 的 Notify 数据（生产由 CBPeripheralDelegate 转发，测试可直接调用）
    func handleNotification(_ data: Data) {
        guard inProgress, let id = activeDeviceID, let opcode = data.first else { return }
        resetTimeout()

        switch opcode {
        case TimeSyncResponse.opcode: // 0x10
            guard step == .awaitingTimeSync, let resp = TimeSyncResponse.decode(data) else { return }
            guard resp.status == 0 else {
                fail("校时失败 (status=\(resp.status))")
                return
            }
            let cursor = store?.historyCursor(for: id) ?? 0
            sendReadHistory(sinceSeq: nextSinceSeq(after: cursor, latestSeq: resp.latestSeq))

        case HistoryHeader.opcode: // 0x11
            guard step == .awaitingHeader, let hdr = HistoryHeader.decode(data) else { return }
            if hdr.status == HistoryHeader.statusCursorReset {
                guard !didRetryCursorReset else {
                    fail("设备历史游标重置失败 (status=3)")
                    return
                }
                didRetryCursorReset = true
                store?.setHistoryCursor(0, for: id)
                sendReadHistory(sinceSeq: 0)
                return
            }
            guard hdr.status == HistoryHeader.statusOK else {
                fail("读取历史失败 (status=\(hdr.status))")
                return
            }
            if hdr.count == 0 {
                // count == 0 直接完成，不再有 END
                completeSuccessfully(at: nowProvider())
                return
            }
            header = hdr
            expectedPacketSeq = 0
            receivedRecords = 0
            step = .receivingData
            var st = deviceStates[id] ?? HistorySyncDeviceState()
            st.totalCount = Int(hdr.count)
            st.receivedCount = 0
            deviceStates[id] = st

        case HistoryDataPacket.opcode: // 0x12
            guard step == .receivingData, let hdr = header else { return }
            switch HistoryDataPacket.decode(data) {
            case .failure(let err):
                fail("历史数据校验失败 (\(Self.describe(err)))")
            case .success(let pkt):
                guard pkt.packetSeq == expectedPacketSeq else {
                    fail("历史包序号不连续 (期望 \(expectedPacketSeq)，收到 \(pkt.packetSeq))")
                    return
                }
                pendingWindowRecords.append(contentsOf: pkt.records)
                receivedRecords += pkt.records.count
                expectedPacketSeq &+= 1

                var st = deviceStates[id] ?? HistorySyncDeviceState()
                st.receivedCount = min(receivedRecords, Int(hdr.count))
                deviceStates[id] = st

                // 每满 4 包或最后不足 4 包的窗口收满时：先整窗合并落盘并推进游标，再回 ACK [0x13][next_packet_seq]
                if expectedPacketSeq % Self.ackWindowSize == 0 || receivedRecords >= Int(hdr.count) {
                    flushPendingWindow(for: id, context: hdr.mergeContext)
                    write(HistorySyncCommand.ack(nextPacketSeq: expectedPacketSeq), withResponse: false)
                }
            }

        case HistoryEnd.opcode: // 0x14
            guard step == .receivingData, let hdr = header, let end = HistoryEnd.decode(data) else { return }
            guard end.status == 0 else {
                fail("设备结束同步异常 (status=\(end.status))")
                return
            }
            flushPendingWindow(for: id, context: hdr.mergeContext)
            batchesCompleted += 1
            // 仅当本批确实达到 max_count 上限被截断且设备仍有更新记录时，才在同一连接继续补拉
            if hdr.count >= HistorySyncCommand.maxRecordsPerRequest,
               end.lastSeq < hdr.latestSeq,
               batchesCompleted < Self.maxBatchesPerConnection {
                sendReadHistory(sinceSeq: nextSinceSeq(after: end.lastSeq, latestSeq: hdr.latestSeq))
                return
            }
            completeSuccessfully(at: nowProvider())

        default:
            break
        }
    }

    func handleTimeout(at now: Date? = nil) {
        guard inProgress else { return }
        fail("同步超时，请靠近设备后重试", at: now)
    }

    private func completeSuccessfully(at now: Date) {
        guard let id = activeDeviceID else { return }
        lastSuccessAt[id] = now
        cooldownUntil[id] = nil
        var st = deviceStates[id] ?? HistorySyncDeviceState()
        st.phase = .idle
        st.lastSyncAt = now
        st.lastAddedCount = insertedRecords
        st.errorMessage = nil
        if st.totalCount > 0 { st.receivedCount = st.totalCount }
        deviceStates[id] = st
        cleanup(sendAbort: false, at: now)
    }

    private func fail(_ message: String, at now: Date? = nil) {
        guard inProgress, let id = activeDeviceID else { return }
        let failTime = now ?? nowProvider()
        cooldownUntil[id] = failTime.addingTimeInterval(Self.failureCooldown)
        var st = deviceStates[id] ?? HistorySyncDeviceState()
        st.phase = .failed
        st.errorMessage = message
        deviceStates[id] = st
        cleanup(sendAbort: true, at: failTime)
    }

    private func cleanup(sendAbort: Bool, at now: Date) {
        timeoutTimer?.invalidate()
        timeoutTimer = nil
        step = .idle

        let link = mockLink
        let p = peripheral
        let c = central
        let chr = syncChar

        mockLink = nil
        syncChar = nil
        peripheral = nil
        central = nil
        activeDeviceID = nil
        header = nil
        pendingWindowRecords.removeAll() // 未 ACK 的半窗丢弃，游标停留在上次已确认窗口
        inProgress = false

        if let link {
            link.disconnect(sendAbort: sendAbort)
            pumpQueue(at: now)
            return
        }

        if sendAbort, let p, let chr, p.state == .connected {
            p.writeValue(HistorySyncCommand.abort(), for: chr, type: .withoutResponse)
        }
        if let p, p.state != .disconnected {
            c?.cancelPeripheralConnection(p)
        }

        // 主动断开后稍作延迟恢复广播扫描，再调度下一台排队设备，避免抢连接
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak c] in
            Task { @MainActor in
                guard let self else { return }
                if let c, c.state == .poweredOn,
                   !self.inProgress,
                   self.store?.calibrating != true,
                   self.store?.otaManager?.inProgress != true {
                    c.scanForPeripherals(withServices: nil,
                                         options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
                }
                self.pumpQueue(at: self.nowProvider())
            }
        }
    }

    private func write(_ data: Data, withResponse: Bool) {
        if let mockLink {
            mockLink.write(data, withResponse: withResponse)
            return
        }
        guard let p = peripheral, let chr = syncChar, p.state == .connected else { return }
        p.writeValue(data, for: chr, type: withResponse ? .withResponse : .withoutResponse)
    }

    private func resetTimeout() {
        timeoutTimer?.invalidate()
        timeoutTimer = Timer.scheduledTimer(withTimeInterval: timeoutInterval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.handleTimeout() }
        }
    }

    private static func describe(_ err: HistoryDataPacket.DecodeError) -> String {
        switch err {
        case .tooShort: return "长度不足"
        case .wrongOpcode: return "指令字错误"
        case .invalidCount(let c): return "条数异常 \(c)"
        case .lengthMismatch(let exp, let act): return "长度 \(act)!=\(exp)"
        case .invalidRecord(let idx): return "第 \(idx) 条 CRC/格式错误"
        }
    }

    // MARK: - 由 SensorStore 转发的 CBCentralManager 连接事件

    func centralDidConnect(_ p: CBPeripheral) {
        guard inProgress, p.identifier == activeDeviceID else { return }
        step = .discovering
        p.delegate = self
        p.discoverServices([Self.serviceUUID])
        resetTimeout()
    }

    func centralDidFailToConnect(_ p: CBPeripheral? = nil) {
        guard inProgress, p == nil || p?.identifier == activeDeviceID else { return }
        fail("连接设备失败，请靠近后重试")
    }

    func centralDidDisconnect(_ p: CBPeripheral? = nil) {
        guard inProgress, p == nil || p?.identifier == activeDeviceID else { return }
        fail("同步过程中连接断开")
    }

    // MARK: - CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil,
              let svc = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            Task { @MainActor in self.fail("设备不支持历史同步 (缺少 0xDA1C 服务)") }
            return
        }
        peripheral.discoverCharacteristics([Self.characteristicUUID], for: svc)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil,
              let chr = service.characteristics?.first(where: { $0.uuid == Self.characteristicUUID }) else {
            Task { @MainActor in self.fail("未找到历史同步特征值 (0xDA20)") }
            return
        }
        Task { @MainActor in
            guard self.inProgress, peripheral.identifier == self.activeDeviceID else { return }
            self.syncChar = chr
            // 必须等 didUpdateNotificationStateFor 确认 isNotifying == true 后再写 TIME_SYNC
            peripheral.setNotifyValue(true, for: chr)
            self.resetTimeout()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.characteristicUUID else { return }
        let notifyError = error != nil
        let isNotifying = characteristic.isNotifying
        Task { @MainActor in
            guard self.inProgress, peripheral.identifier == self.activeDeviceID else { return }
            if notifyError {
                self.fail("订阅历史同步通知失败")
                return
            }
            guard isNotifying else { return }
            self.beginTimeSync()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.characteristicUUID else { return }
        let hasError = error != nil
        let value = characteristic.value
        Task { @MainActor in
            guard self.inProgress, peripheral.identifier == self.activeDeviceID else { return }
            if hasError {
                self.fail("接收历史数据失败")
                return
            }
            if let value { self.handleNotification(value) }
        }
    }
}
