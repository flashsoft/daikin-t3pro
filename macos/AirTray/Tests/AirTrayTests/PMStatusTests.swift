import XCTest
@testable import AirTray

@MainActor
final class PMStatusTests: XCTestCase {
    private let home = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
    private let t0 = Date(timeIntervalSince1970: 1_765_000_000)

    /// CoreBluetooth 会把旧扫描响应缓存后重复附在后续广播上：相同内容不能刷新 updatedAt，否则过期检测失效。
    func testRepeatedCachedScanResponseDoesNotRefreshTimestamp() {
        withStore { store in
            store.handleDiscovery(localData: advPacket(seq: 1), hasMijia: false,
                                  manufacturerData: pmScanResponse(state: 0, elapsed: 86, remain: 174, cycle: 300),
                                  deviceID: home, at: t0)
            XCTAssertEqual(store.devices[home]?.pmStatus?.updatedAt, t0)
            XCTAssertEqual(store.devices[home]?.pmStatus?.remainSec, 174)

            // 7 秒后收到内容完全相同的缓存副本：真实设备 elapsed 每秒递增，不可能不变
            store.handleDiscovery(localData: advPacket(seq: 2), hasMijia: false,
                                  manufacturerData: pmScanResponse(state: 0, elapsed: 86, remain: 174, cycle: 300),
                                  deviceID: home, at: t0.addingTimeInterval(7))
            XCTAssertEqual(store.devices[home]?.pmStatus?.updatedAt, t0)

            // 90 秒后收到真实新样本（elapsed 前进到 183）：正常刷新
            let t1 = t0.addingTimeInterval(90)
            store.handleDiscovery(localData: advPacket(seq: 3), hasMijia: false,
                                  manufacturerData: pmScanResponse(state: 0, elapsed: 183, remain: 77, cycle: 300),
                                  deviceID: home, at: t1)
            XCTAssertEqual(store.devices[home]?.pmStatus?.updatedAt, t1)
            XCTAssertEqual(store.devices[home]?.pmStatus?.remainSec, 77)
        }
    }

    /// 扫描响应可能单独成回调（不带 DA1C）或与米家 FE95 广播一起到达，都应被接收。
    func testScanResponseWithoutLocalAdvIsAccepted() {
        withStore { store in
            store.handleDiscovery(localData: advPacket(seq: 1), hasMijia: false, manufacturerData: nil,
                                  deviceID: home, at: t0)
            XCTAssertNil(store.devices[home]?.pmStatus)

            store.handleDiscovery(localData: nil, hasMijia: false,
                                  manufacturerData: pmScanResponse(state: 1, elapsed: 4, remain: 36, cycle: 300),
                                  deviceID: home, at: t0.addingTimeInterval(6))
            XCTAssertEqual(store.devices[home]?.pmStatus?.state, 1)
            XCTAssertEqual(store.devices[home]?.pmStatus?.remainSec, 36)

            store.handleDiscovery(localData: nil, hasMijia: true,
                                  manufacturerData: pmScanResponse(state: 2, elapsed: 12, remain: 28, cycle: 300),
                                  deviceID: home, at: t0.addingTimeInterval(8))
            XCTAssertEqual(store.devices[home]?.pmStatus?.state, 2)
            XCTAssertEqual(store.devices[home]?.pmStatus?.remainSec, 28)
        }
    }

    /// 扫描响应先于首个 DA1C 广播到达时先暂存，设备创建后立即生效且保留原始时间戳。
    func testScanResponseBeforeFirstAdvIsBuffered() {
        withStore { store in
            store.handleDiscovery(localData: nil, hasMijia: false,
                                  manufacturerData: pmScanResponse(state: 2, elapsed: 20, remain: 20, cycle: 300),
                                  deviceID: home, at: t0)
            XCTAssertTrue(store.devices.isEmpty)

            store.handleDiscovery(localData: advPacket(seq: 1), hasMijia: false, manufacturerData: nil,
                                  deviceID: home, at: t0.addingTimeInterval(2))
            XCTAssertEqual(store.devices[home]?.pmStatus?.state, 2)
            XCTAssertEqual(store.devices[home]?.pmStatus?.remainSec, 20)
            XCTAssertEqual(store.devices[home]?.pmStatus?.updatedAt, t0)
        }
    }

    /// v1.1.9：bit1=1 表示 Unix 秒，按真实采样时刻还原 updatedAt；相同时间戳的重复投递被忽略。
    func testExtendedEpochTimestampCorrectsAgeAndDeduplicates() {
        withStore { store in
            let epochNow = UInt32(t0.timeIntervalSince1970)
            let sampledAt = epochNow - 12 // 设备 12 秒前派发，CoreBluetooth 现在才送达
            store.handleDiscovery(localData: advPacket(seq: 1), hasMijia: false,
                                  manufacturerData: pmScanResponseV2(state: 0, elapsed: 100, remain: 160, cycle: 600,
                                                                     timestamp: sampledAt, isEpoch: true),
                                  deviceID: home, at: t0)
            let st = store.devices[home]?.pmStatus
            XCTAssertEqual(st?.timestampIsEpoch, true)
            XCTAssertEqual(st?.sampleTimestamp, sampledAt)
            XCTAssertEqual(st?.updatedAt, t0.addingTimeInterval(-12))
            XCTAssertEqual(st?.liveRemain(at: t0), 148)

            // 5 秒后 CoreBluetooth 重复投递同一包：忽略
            store.handleDiscovery(localData: nil, hasMijia: true,
                                  manufacturerData: pmScanResponseV2(state: 0, elapsed: 100, remain: 160, cycle: 600,
                                                                     timestamp: sampledAt, isEpoch: true),
                                  deviceID: home, at: t0.addingTimeInterval(5))
            XCTAssertEqual(store.devices[home]?.pmStatus?.updatedAt, t0.addingTimeInterval(-12))

            // 设备新派发（时间戳前进 6 秒）：接受
            let t1 = t0.addingTimeInterval(6)
            store.handleDiscovery(localData: advPacket(seq: 2), hasMijia: false,
                                  manufacturerData: pmScanResponseV2(state: 0, elapsed: 106, remain: 154, cycle: 600,
                                                                     timestamp: epochNow + 6, isEpoch: true),
                                  deviceID: home, at: t1)
            XCTAssertEqual(store.devices[home]?.pmStatus?.liveRemain(at: t1), 154)
        }
    }

    /// v1.1.9：bit1=0 表示开机秒数，不能被当作 1970 年的 Unix 时间；按到达时间计时并按时间戳去重。
    func testExtendedBootTimeFlagIsNotTreatedAsEpoch() {
        withStore { store in
            store.handleDiscovery(localData: advPacket(seq: 1), hasMijia: false,
                                  manufacturerData: pmScanResponseV2(state: 1, elapsed: 4, remain: 36, cycle: 600,
                                                                     timestamp: 42, isEpoch: false),
                                  deviceID: home, at: t0)
            let st = store.devices[home]?.pmStatus
            XCTAssertEqual(st?.timestampIsEpoch, false)
            XCTAssertEqual(st?.sampleTimestamp, 42)
            XCTAssertEqual(st?.updatedAt, t0)

            store.handleDiscovery(localData: nil, hasMijia: false,
                                  manufacturerData: pmScanResponseV2(state: 1, elapsed: 4, remain: 36, cycle: 600,
                                                                     timestamp: 42, isEpoch: false),
                                  deviceID: home, at: t0.addingTimeInterval(6))
            XCTAssertEqual(store.devices[home]?.pmStatus?.updatedAt, t0)

            store.handleDiscovery(localData: nil, hasMijia: false,
                                  manufacturerData: pmScanResponseV2(state: 2, elapsed: 10, remain: 30, cycle: 600,
                                                                     timestamp: 48, isEpoch: false),
                                  deviceID: home, at: t0.addingTimeInterval(6))
            XCTAssertEqual(store.devices[home]?.pmStatus?.state, 2)
            XCTAssertEqual(store.devices[home]?.pmStatus?.updatedAt, t0.addingTimeInterval(6))
        }
    }

    /// 剩余归零时提示即将切换；超过 20 秒无真实新样本则判定过期，不再显示卡住的 00:00 倒计时。
    func testStaleAndZeroRemainNeverShowStuckZeroCountdown() {
        let st = PMWorkStatus(state: 0, elapsedSec: 559, remainSec: 1, cycleSec: 600, updatedAt: t0)
        XCTAssertEqual(st.countdownSubtitle(at: t0.addingTimeInterval(1)), "休眠 · 即将开启")
        XCTAssertFalse(st.isStale(at: t0.addingTimeInterval(20)))
        XCTAssertTrue(st.isStale(at: t0.addingTimeInterval(21)))
        XCTAssertNil(st.countdownSubtitle(at: t0.addingTimeInterval(21)))
        XCTAssertNil(st.detailText(at: t0.addingTimeInterval(21)))
    }

    /// 调用方时钟略早于 updatedAt（如定时器 fireDate 滞后或时钟偏差）时，不得出现负数已持续或超出 remainSec 的剩余。
    func testClockBeforeSampleNeverProducesNegativeElapsedOrInflatedRemain() {
        let st = PMWorkStatus(state: 2, elapsedSec: 5, remainSec: 35, cycleSec: 300, updatedAt: t0)
        let earlier = t0.addingTimeInterval(-100)
        XCTAssertEqual(st.liveElapsed(at: earlier), 5)
        XCTAssertEqual(st.liveRemain(at: earlier), 35)
        XCTAssertEqual(st.detailText(at: earlier), "测量中 · 已开启 00:05 · 剩余 00:35")
        XCTAssertFalse(st.countdownSubtitle(at: earlier)?.contains("-") ?? true)
    }

    private func withStore(_ body: (SensorStore) -> Void) {
        let suite = "com.daikin.airtray.pm-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        body(SensorStore(defaults: defaults, startsServices: false))
    }

    private func advPacket(seq: UInt16, co2: UInt16 = 550) -> Data {
        Data([
            0xD1, 0x01, 0xEB, 0x00, 0xF4, 0x01,
            UInt8(co2 & 0xFF), UInt8(co2 >> 8),
            3, 0, 3, 0, 0xFF, 0xFF, 90, 0x07, 0x01,
            UInt8(seq & 0xFF), UInt8(seq >> 8),
            1, 1, 6
        ])
    }

    private func pmScanResponse(state: UInt8, elapsed: UInt16, remain: UInt16, cycle: UInt16) -> Data {
        Data([
            0x1C, 0xDA, state,
            UInt8(elapsed & 0xFF), UInt8(elapsed >> 8),
            UInt8(remain & 0xFF), UInt8(remain >> 8),
            UInt8(cycle & 0xFF), UInt8(cycle >> 8),
            1
        ])
    }

    private func pmScanResponseV2(state: UInt8, elapsed: UInt16, remain: UInt16, cycle: UInt16,
                                  timestamp: UInt32, isEpoch: Bool, healthy: Bool = true) -> Data {
        let flags: UInt8 = (healthy ? 0x01 : 0) | (isEpoch ? 0x02 : 0)
        return Data([
            0x1C, 0xDA, state,
            UInt8(elapsed & 0xFF), UInt8(elapsed >> 8),
            UInt8(remain & 0xFF), UInt8(remain >> 8),
            UInt8(cycle & 0xFF), UInt8(cycle >> 8),
            flags,
            UInt8(timestamp & 0xFF), UInt8((timestamp >> 8) & 0xFF),
            UInt8((timestamp >> 16) & 0xFF), UInt8((timestamp >> 24) & 0xFF)
        ])
    }
}
