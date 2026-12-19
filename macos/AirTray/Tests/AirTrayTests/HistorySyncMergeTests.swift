import XCTest
@testable import AirTray

@MainActor
final class HistorySyncMergeTests: XCTestCase {
    private let devA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let devB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    // 对齐到当前整分钟，确保 loadHistory 的 7 天裁剪（基于系统当前时间）在重载持久化数据时不会误删测试点
    private let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)

    func testMergeFillsGapInSortedOrderAndDeduplicatesWithin60Seconds() {
        withStore { store, defaults in
            // Existing Mac high-frequency live points at now-1200, now-600, now
            store.ingest(advPacket(co2: 700, seq: 1, pm25: 15, pm10: 20), deviceID: devA, at: now.addingTimeInterval(-1200))
            store.ingest(advPacket(co2: 720, seq: 2, pm25: 16, pm10: 21), deviceID: devA, at: now.addingTimeInterval(-600))
            store.ingest(advPacket(co2: 750, seq: 3, pm25: 18, pm10: 24), deviceID: devA, at: now)

            let ctx = HistoryMergeContext(bootFirstSeq: 1, epochNow: UInt32(now.timeIntervalSince1970), uptimeNow: 10_000)
            let records = [
                // Gap point 30 min ago -> should be inserted
                makeRecord(seq: 1, timestamp: UInt32(now.addingTimeInterval(-1800).timeIntervalSince1970), co2: 650),
                // 59s before existing Mac point at now-1200 -> duplicate, skip
                makeRecord(seq: 2, timestamp: UInt32(now.addingTimeInterval(-1259).timeIntervalSince1970), co2: 999),
                // 59s after existing Mac point at now-600 -> duplicate, skip
                makeRecord(seq: 3, timestamp: UInt32(now.addingTimeInterval(-541).timeIntervalSince1970), co2: 999),
                // Exactly 60s before existing Mac point at now-600 -> boundary, should be kept
                makeRecord(seq: 4, timestamp: UInt32(now.addingTimeInterval(-660).timeIntervalSince1970), co2: 710),
                // Gap point 10 min in past? Too close to now-600? Use now-300 -> inserted
                makeRecord(seq: 5, timestamp: UInt32(now.addingTimeInterval(-300).timeIntervalSince1970), co2: 735)
            ]

            let result = store.mergeHistoryRecords(records, context: ctx, for: devA, at: now)
            XCTAssertEqual(result.inserted, 3)
            XCTAssertEqual(result.skippedDuplicate, 2)
            XCTAssertEqual(result.maxSeq, 5)
            XCTAssertEqual(store.historyCursor(for: devA), 5)
            XCTAssertEqual(defaults.integer(forKey: "history_sync_seq_\(devA.uuidString)"), 5)

            let hist = store.devices[devA]!.history
            let dates = hist.map(\.date)
            XCTAssertEqual(dates, dates.sorted(), "History must remain sorted ascending by date")
            // Existing Mac high-frequency points must be preserved untouched (not overwritten by 999)
            XCTAssertTrue(hist.contains { $0.date == now.addingTimeInterval(-1200) && $0.co2 == 700 })
            XCTAssertTrue(hist.contains { $0.date == now.addingTimeInterval(-600) && $0.co2 == 720 })
            XCTAssertTrue(hist.contains { $0.date == now && $0.co2 == 750 })
            XCTAssertFalse(hist.contains { $0.co2 == 999 })
            // Inserted gap points
            XCTAssertTrue(hist.contains { $0.date == now.addingTimeInterval(-1800) && $0.co2 == 650 })
            XCTAssertTrue(hist.contains { $0.date == now.addingTimeInterval(-660) && $0.co2 == 710 })
            XCTAssertTrue(hist.contains { $0.date == now.addingTimeInterval(-300) && $0.co2 == 735 })
        }
    }

    func testRepeatedSyncIsIdempotent() {
        withStore { store, _ in
            store.ingest(advPacket(co2: 800, seq: 1), deviceID: devA, at: now)
            let ctx = HistoryMergeContext(bootFirstSeq: 1, epochNow: UInt32(now.timeIntervalSince1970), uptimeNow: 5000)
            let epochNow = UInt32(now.timeIntervalSince1970)
            let batch: [HistoryRecord] = (0..<6).map { (i: Int) -> HistoryRecord in
                let offset = UInt32(3600 - i * 600)
                return makeRecord(seq: UInt32(i + 1), timestamp: epochNow - offset, co2: UInt16(600 + i))
            }

            let first = store.mergeHistoryRecords(batch, context: ctx, for: devA, at: now)
            let snapshot = store.devices[devA]!.history.map { "\($0.date.timeIntervalSince1970)-\($0.co2)" }

            // Re-sync exact same records (e.g. cursor reset or overlapping window)
            store.setHistoryCursor(0, for: devA)
            let second = store.mergeHistoryRecords(batch, context: ctx, for: devA, at: now)
            let snapshotAfter = store.devices[devA]!.history.map { "\($0.date.timeIntervalSince1970)-\($0.co2)" }

            XCTAssertEqual(first.inserted, 6)
            XCTAssertEqual(second.inserted, 0)
            XCTAssertEqual(second.skippedDuplicate, 6)
            XCTAssertEqual(snapshot, snapshotAfter)
        }
    }

    func testUnsyncedCurrentBootTimeConversionAndOldBootSkip() {
        withStore { store, defaults in
            let epochNow = UInt32(now.timeIntervalSince1970)
            let uptimeNow: UInt32 = 7200 // 2 hours uptime
            let bootFirstSeq: UInt32 = 100
            let ctx = HistoryMergeContext(bootFirstSeq: bootFirstSeq, epochNow: epochNow, uptimeNow: uptimeNow)

            let records = [
                // Older boot without time sync (seq < boot_first_seq): cannot timestamp -> skip, count, advance cursor
                HistoryRecord(flags: 0x0E, health: 0x07, seq: 98, timestamp: 3500,
                              tempX10: 210, humX10: 450, co2: 590, pm25Raw: 8, pm10Raw: 12),
                HistoryRecord(flags: 0x0E, health: 0x07, seq: 99, timestamp: 3600,
                              tempX10: 210, humX10: 450, co2: 595, pm25Raw: 8, pm10Raw: 12),
                // Current boot without time sync (seq >= boot_first_seq): epoch_now - (uptime_now - timestamp)
                // 600s ago -> epochNow - 600
                HistoryRecord(flags: 0x0E, health: 0x07, seq: 100, timestamp: 6600,
                              tempX10: 225, humX10: 500, co2: 630, pm25Raw: 10, pm10Raw: 14),
                // 1200s ago -> epochNow - 1200
                HistoryRecord(flags: 0x0E, health: 0x07, seq: 101, timestamp: 6000,
                              tempX10: 230, humX10: 510, co2: 640, pm25Raw: 11, pm10Raw: 15),
                // Current boot WITH time sync: use record.timestamp directly
                makeRecord(seq: 102, timestamp: epochNow - 300, co2: 655)
            ]

            let result = store.mergeHistoryRecords(records, context: ctx, for: devA, at: now)
            XCTAssertEqual(result.inserted, 3)
            XCTAssertEqual(result.skippedOldBoot, 2)
            XCTAssertEqual(result.maxSeq, 102)
            XCTAssertEqual(store.historyCursor(for: devA), 102)
            XCTAssertEqual(defaults.integer(forKey: "history_sync_seq_\(devA.uuidString)"), 102)

            let hist = store.devices[devA]!.history
            XCTAssertEqual(hist.count, 3)
            guard hist.count == 3 else { return }
            XCTAssertEqual(hist[0].date, Date(timeIntervalSince1970: TimeInterval(epochNow - 1200)))
            XCTAssertEqual(hist[0].co2, 640)
            XCTAssertEqual(hist[1].date, Date(timeIntervalSince1970: TimeInterval(epochNow - 600)))
            XCTAssertEqual(hist[1].co2, 630)
            XCTAssertEqual(hist[2].date, Date(timeIntervalSince1970: TimeInterval(epochNow - 300)))
            XCTAssertEqual(hist[2].co2, 655)
        }
    }

    func testOutOfRangeFutureAndOldRecordsIgnoredButCursorAdvances() {
        withStore { store, _ in
            let epochNow = UInt32(now.timeIntervalSince1970)
            let ctx = HistoryMergeContext(bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 100_000)
            let eightDays: UInt32 = 8 * 24 * 3600
            let records = [
                makeRecord(seq: 1, timestamp: epochNow - eightDays, co2: 500),       // > 7 days old -> skip
                makeRecord(seq: 2, timestamp: epochNow + 301, co2: 510),             // > 5 min future -> skip
                makeRecord(seq: 3, timestamp: epochNow + 299, co2: 520),             // within 5 min future -> keep
                makeRecord(seq: 4, timestamp: epochNow - 3600, co2: 530)             // normal -> keep
            ]

            let result = store.mergeHistoryRecords(records, context: ctx, for: devA, at: now)
            XCTAssertEqual(result.inserted, 2)
            XCTAssertEqual(result.skippedOutOfRange, 2)
            XCTAssertEqual(store.historyCursor(for: devA), 4)
            let co2s = store.devices[devA]!.history.map(\.co2)
            XCTAssertEqual(co2s, [530, 520])
        }
    }

    func testMergeCompactsOldPointsTrimsWeekAndPersistsImmediately() {
        withStore { store, defaults in
            let epochNow = UInt32(now.timeIntervalSince1970)
            let ctx = HistoryMergeContext(bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 100_000)
            // Seed 3 Mac high-frequency live points within the same minute 3 hours ago
            let threeHoursAgo = now.addingTimeInterval(-3 * 3600)
            let baseMinute = Date(timeIntervalSince1970: floor(threeHoursAgo.timeIntervalSince1970 / 60) * 60)
            store.ingest(advPacket(co2: 601, seq: 1), deviceID: devA, at: baseMinute.addingTimeInterval(5))
            store.ingest(advPacket(co2: 602, seq: 2), deviceID: devA, at: baseMinute.addingTimeInterval(25))
            store.ingest(advPacket(co2: 603, seq: 3), deviceID: devA, at: baseMinute.addingTimeInterval(45))
            XCTAssertEqual(store.devices[devA]?.history.count, 3)

            // Merging a history gap point triggers compaction + immediate saveHistory
            let records = [
                makeRecord(seq: 1, timestamp: epochNow - 1800, co2: 650)
            ]

            let result = store.mergeHistoryRecords(records, context: ctx, for: devA, at: now)
            XCTAssertEqual(result.inserted, 1)

            let reloaded = SensorStore(defaults: defaults, startsServices: false)
            let persisted = reloaded.devices[devA]?.history ?? []
            XCTAssertEqual(persisted.count, 2, "Points older than 2h in same minute should compact to 1, and saveHistory must run immediately")
            XCTAssertEqual(persisted.first?.co2, 603)
            XCTAssertEqual(persisted.last?.co2, 650)
        }
    }

    func testCursorsAreIndependentPerDevice() {
        withStore { store, _ in
            let ctx = HistoryMergeContext(bootFirstSeq: 1, epochNow: UInt32(now.timeIntervalSince1970), uptimeNow: 1000)
            store.mergeHistoryRecords([makeRecord(seq: 10, timestamp: UInt32(now.timeIntervalSince1970) - 600)],
                                      context: ctx, for: devA, at: now)
            store.mergeHistoryRecords([makeRecord(seq: 25, timestamp: UInt32(now.timeIntervalSince1970) - 600)],
                                      context: ctx, for: devB, at: now)
            XCTAssertEqual(store.historyCursor(for: devA), 10)
            XCTAssertEqual(store.historyCursor(for: devB), 25)
        }
    }

    func testInvalidPMNeverBecomesSentinelZeroOrStaleAndIsSkippedInStatsAndPersistence() {
        withStore { store, defaults in
            let epochNow = UInt32(now.timeIntervalSince1970)
            let ctx = HistoryMergeContext(bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 1000)

            // Seed a valid live PM reading first
            store.ingest(advPacket(co2: 600, seq: 1, pm25: 25, pm10: 35), deviceID: devA, at: now.addingTimeInterval(-1800))

            let records = [
                // pm_valid = 0 (sleeping) with stale raw bytes -> must be nil, NOT 25/35 and NOT 0
                HistoryRecord(flags: 0x0D, health: 0x03, seq: 1, timestamp: epochNow - 1200,
                              tempX10: 230, humX10: 500, co2: 620, pm25Raw: 77, pm10Raw: 88),
                // pm_valid = 1 but 0xFFFF sentinel -> must be nil, NOT 65535
                HistoryRecord(flags: 0x0F, health: 0x07, seq: 2, timestamp: epochNow - 600,
                              tempX10: 235, humX10: 505, co2: 640, pm25Raw: 0xFFFF, pm10Raw: 0xFFFF),
                // Valid PM
                HistoryRecord(flags: 0x0F, health: 0x07, seq: 3, timestamp: epochNow - 300,
                              tempX10: 240, humX10: 510, co2: 660, pm25Raw: 12, pm10Raw: 20)
            ]
            store.mergeHistoryRecords(records, context: ctx, for: devA, at: now)

            let hist = store.devices[devA]!.history
            XCTAssertEqual(hist.count, 4)
            XCTAssertNil(hist[1].pm25)
            XCTAssertNil(hist[1].pm10)
            XCTAssertNil(hist[2].pm25)
            XCTAssertNil(hist[2].pm10)
            XCTAssertEqual(hist[3].pm25, 12)
            XCTAssertEqual(hist[3].pm10, 20)

            // Chart & stats for PM2.5 / PM10 must skip nil points completely
            let pm25Stats = HistoryMetric.pm25.statistics(in: hist)
            XCTAssertEqual(pm25Stats.count, 2)
            XCTAssertEqual(pm25Stats.min, 12)
            XCTAssertEqual(pm25Stats.max, 25)
            XCTAssertEqual(pm25Stats.average, 18.5)
            XCTAssertEqual(pm25Stats.current, 12)

            // CO2 stats still include all 4 points
            let co2Stats = HistoryMetric.co2.statistics(in: hist)
            XCTAssertEqual(co2Stats.count, 4)
            XCTAssertEqual(co2Stats.max, 660)

            // Persistence round-trip: nil stays nil, valid stays valid
            let reloaded = SensorStore(defaults: defaults, startsServices: false)
            let reloadedHist = reloaded.devices[devA]!.history
            XCTAssertEqual(reloadedHist.count, 4)
            XCTAssertNil(reloadedHist[1].pm25)
            XCTAssertNil(reloadedHist[1].pm10)
            XCTAssertNil(reloadedHist[2].pm25)
            XCTAssertNil(reloadedHist[2].pm10)
            XCTAssertEqual(reloadedHist[3].pm25, 12)
            XCTAssertEqual(reloadedHist[3].pm10, 20)
        }
    }

    func testLegacyHistoryPersistenceCompatibilityAndSentinelSanitization() {
        withStore { _, defaults in
            let ts = Date().addingTimeInterval(-600).timeIntervalSince1970
            let legacy: [[String: Any]] = [
                ["t": ts, "temp": 22.5, "hum": 50.0, "co2": 610, "pm25": 14, "pm10": 22],
                ["t": ts + 120, "temp": 22.6, "hum": 50.1, "co2": 615, "pm25": 65535, "pm10": 65535],
                ["t": ts + 240, "temp": 22.7, "hum": 50.2, "co2": 620] // missing pm keys
            ]
            defaults.set(legacy, forKey: "air_history_\(devA.uuidString)")

            let store = SensorStore(defaults: defaults, startsServices: false)
            let hist = store.devices[devA]!.history
            XCTAssertEqual(hist.count, 3)
            XCTAssertEqual(hist[0].pm25, 14)
            XCTAssertEqual(hist[0].pm10, 22)
            XCTAssertNil(hist[1].pm25)
            XCTAssertNil(hist[1].pm10)
            XCTAssertNil(hist[2].pm25)
            XCTAssertNil(hist[2].pm10)
        }
    }

    func testInvalidTHAndCO2FlagsAreRespectedInStats() {
        withStore { store, _ in
            let epochNow = UInt32(now.timeIntervalSince1970)
            let ctx = HistoryMergeContext(bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 1000)
            let records = [
                // Only CO2 valid (th_valid = 0)
                HistoryRecord(flags: 0x09, health: 0x02, seq: 1, timestamp: epochNow - 600,
                              tempX10: 0, humX10: 0, co2: 700, pm25Raw: 0xFFFF, pm10Raw: 0xFFFF),
                // Only TH valid (co2_valid = 0)
                HistoryRecord(flags: 0x05, health: 0x01, seq: 2, timestamp: epochNow - 300,
                              tempX10: 245, humX10: 550, co2: 0, pm25Raw: 0xFFFF, pm10Raw: 0xFFFF),
                // Nothing valid -> skip inserting altogether
                HistoryRecord(flags: 0x01, health: 0x00, seq: 3, timestamp: epochNow - 100,
                              tempX10: 0, humX10: 0, co2: 0, pm25Raw: 0xFFFF, pm10Raw: 0xFFFF)
            ]
            let result = store.mergeHistoryRecords(records, context: ctx, for: devA, at: now)
            XCTAssertEqual(result.inserted, 2)
            XCTAssertEqual(result.skippedNoData, 1)
            XCTAssertEqual(store.historyCursor(for: devA), 3)

            let hist = store.devices[devA]!.history
            XCTAssertEqual(hist.count, 2)
            XCTAssertEqual(HistoryMetric.co2.statistics(in: hist).count, 1)
            XCTAssertEqual(HistoryMetric.co2.statistics(in: hist).current, 700)
            XCTAssertEqual(HistoryMetric.temp.statistics(in: hist).count, 1)
            XCTAssertEqual(HistoryMetric.temp.statistics(in: hist).current, 24.5)
            XCTAssertEqual(HistoryMetric.hum.statistics(in: hist).count, 1)
            XCTAssertEqual(HistoryMetric.hum.statistics(in: hist).current, 55.0)
            XCTAssertEqual(HistoryMetric.pm25.statistics(in: hist).count, 0)
            XCTAssertNil(HistoryMetric.pm25.statistics(in: hist).average)
        }
    }

    // MARK: - Helpers

    private func withStore(_ body: (SensorStore, UserDefaults) -> Void) {
        let suite = "com.daikin.airtray.merge-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SensorStore(defaults: defaults, startsServices: false)
        body(store, defaults)
    }

    private func makeRecord(seq: UInt32, timestamp: UInt32, co2: UInt16 = 600) -> HistoryRecord {
        HistoryRecord(
            flags: 0x0F, health: 0x07, seq: seq, timestamp: timestamp,
            tempX10: 230, humX10: 500, co2: co2, pm25Raw: 10, pm10Raw: 15
        )
    }

    private func advPacket(co2: UInt16, seq: UInt16, pm25: UInt16 = 12, pm10: UInt16 = 18) -> Data {
        let bytes: [UInt8] = [
            0xD1, 0x01,
            0xEB, 0x00,
            0xF4, 0x01,
            UInt8(co2 & 0xFF), UInt8(co2 >> 8),
            UInt8(pm25 & 0xFF), UInt8(pm25 >> 8),
            UInt8(pm10 & 0xFF), UInt8(pm10 >> 8),
            0xFF, 0xFF,
            90,
            0x07,
            0x2D, // bound + ota_ready + ota_0 + historyReady(bit5)
            UInt8(seq & 0xFF), UInt8(seq >> 8),
            1, 1, 8
        ]
        return Data(bytes)
    }
}
