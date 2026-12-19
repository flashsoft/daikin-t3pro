import XCTest
@testable import AirTray

@MainActor
private final class MockHistorySyncLink: HistorySyncLink {
    struct Write: Equatable {
        let data: Data
        let withResponse: Bool
    }

    private(set) var writes: [Write] = []
    private(set) var disconnectCount = 0
    private(set) var abortCount = 0
    var onWrite: ((Data, Bool) -> Void)?
    var onDisconnect: ((Bool) -> Void)?

    func write(_ data: Data, withResponse: Bool) {
        writes.append(Write(data: data, withResponse: withResponse))
        onWrite?(data, withResponse)
    }

    func disconnect(sendAbort: Bool) {
        disconnectCount += 1
        if sendAbort { abortCount += 1 }
        onDisconnect?(sendAbort)
    }
}

@MainActor
final class HistorySyncManagerTests: XCTestCase {
    private let devA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let devB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
    private let t0 = Date(timeIntervalSince1970: 1_765_000_000)

    func testLegacyFirmwareWithoutBit5NeverTriggersSync() {
        withHarness { store, manager, defaults, links, _ in
            store.ingest(advPacket(co2: 600, seq: 1, historyReady: false), deviceID: devA, at: t0)
            XCTAssertTrue(links.createdIDs.isEmpty)
            XCTAssertEqual(manager.state(for: devA).phase, .unsupported)
            XCTAssertFalse(manager.canManualSync(for: devA, at: t0))

            // Even after going offline and coming back online, or 15 minutes later
            store.ingest(advPacket(co2: 605, seq: 2, historyReady: false), deviceID: devA, at: t0.addingTimeInterval(30))
            manager.evaluateAutoSync(at: t0.addingTimeInterval(900))
            XCTAssertTrue(links.createdIDs.isEmpty)

            // Manual sync request must also be ignored for unsupported device
            manager.syncNow(for: devA, at: t0.addingTimeInterval(901))
            XCTAssertTrue(links.createdIDs.isEmpty)
            XCTAssertNil(defaults.object(forKey: "history_sync_seq_\(devA.uuidString)"))
        }
    }

    func testAutoSyncOnFirstDiscoveryOfflineRecoveryAndTenMinutePeriodic() {
        withHarness { store, manager, _, links, clock in
            // 1) First discovery after app launch triggers sync immediately
            store.ingest(advPacket(co2: 600, seq: 1, historyReady: true), deviceID: devA, at: t0)
            XCTAssertEqual(links.createdIDs, [devA])
            completeEmptySync(manager: manager, link: links.last!, at: t0)
            XCTAssertFalse(manager.inProgress)

            // 2) Continuously online (advertising every 10s) before 10 minutes -> no extra sync
            var seq: UInt16 = 2
            for offset in stride(from: 10.0, through: 590.0, by: 10.0) {
                clock.now = t0.addingTimeInterval(offset)
                store.ingest(advPacket(co2: 601, seq: seq, historyReady: true), deviceID: devA, at: clock.now)
                seq &+= 1
            }
            clock.now = t0.addingTimeInterval(599)
            manager.evaluateAutoSync(at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 1)

            // 3) 10 minutes elapsed while continuously online -> periodic catch-up sync
            clock.now = t0.addingTimeInterval(600)
            manager.evaluateAutoSync(at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 2)
            completeEmptySync(manager: manager, link: links.last!, at: clock.now)

            // 4) Device goes offline (>15s silence) then recovers online (past 60s anti-flap) -> syncs before next 10m mark
            clock.now = t0.addingTimeInterval(700)
            store.ingest(advPacket(co2: 602, seq: seq, historyReady: true), deviceID: devA, at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 3)
            completeEmptySync(manager: manager, link: links.last!, at: clock.now)
        }
    }

    func testFullSyncFlowMergesHistoryAdvancesCursorAndDisconnects() {
        withHarness { store, manager, defaults, links, clock in
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            let link = links.last!
            XCTAssertTrue(manager.inProgress)
            XCTAssertEqual(manager.activeDeviceID, devA)
            XCTAssertTrue(store.isSelectionLocked)

            // First write must be TIME_SYNC withResponse
            XCTAssertEqual(link.writes.count, 1)
            XCTAssertEqual(link.writes[0].data.first, 0x10)
            XCTAssertEqual(link.writes[0].data.count, 5)
            XCTAssertTrue(link.writes[0].withResponse)

            let epochNow = UInt32(t0.timeIntervalSince1970)
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 3600, bootFirstSeq: 1, latestSeq: 3))

            // Second write must be READ_HISTORY (since_seq = 0 on first sync, max_count = 1008)
            XCTAssertEqual(link.writes.count, 2)
            XCTAssertEqual(Array(link.writes[1].data), [0x11, 0, 0, 0, 0, 0xF0, 0x03])
            XCTAssertTrue(link.writes[1].withResponse)

            // Send Header with count = 3
            manager.handleNotification(historyHeader(status: 0, count: 3, firstSeq: 1, latestSeq: 3,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 3600))
            XCTAssertEqual(manager.state(for: devA).totalCount, 3)

            // Send Data packet 0 with 3 records
            let records = [
                makeRecord(seq: 1, timestamp: epochNow - 1800, co2: 700),
                makeRecord(seq: 2, timestamp: epochNow - 1200, co2: 730),
                makeRecord(seq: 3, timestamp: epochNow - 600, co2: 760)
            ]
            manager.handleNotification(dataPacket(packetSeq: 0, records: records))

            // Batch merged & cursor persisted immediately after Data packet
            XCTAssertEqual(store.historyCursor(for: devA), 3)
            XCTAssertEqual(defaults.integer(forKey: "history_sync_seq_\(devA.uuidString)"), 3)
            XCTAssertEqual(store.devices[devA]?.history.count, 4) // 1 live + 3 history
            XCTAssertEqual(manager.state(for: devA).receivedCount, 3)

            // Send END
            manager.handleNotification(endPacket(status: 0, lastSeq: 3))
            XCTAssertFalse(manager.inProgress)
            XCTAssertNil(manager.activeDeviceID)
            XCTAssertFalse(store.isSelectionLocked)
            XCTAssertEqual(link.disconnectCount, 1)
            XCTAssertEqual(link.abortCount, 0)
            XCTAssertEqual(manager.state(for: devA).phase, .idle)
            XCTAssertEqual(manager.state(for: devA).lastAddedCount, 3)
            XCTAssertNotNil(manager.state(for: devA).lastSyncAt)

            // Next incremental sync must send since_seq = 4 (cursor + 1)
            clock.now = t0.addingTimeInterval(60)
            store.ingest(advPacket(co2: 805, seq: 2, historyReady: true), deviceID: devA, at: clock.now)
            manager.syncNow(for: devA, at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 2)
            let link2 = links.last!
            manager.handleNotification(timeSyncResponse(epochNow: epochNow + 60, uptimeNow: 3660, bootFirstSeq: 1, latestSeq: 3))
            XCTAssertEqual(Array(link2.writes[1].data), [0x11, 4, 0, 0, 0, 0xF0, 0x03])
        }
    }

    func testHeaderCountZeroCompletesImmediatelyWithoutEnd() {
        withHarness { store, manager, _, links, _ in
            store.setHistoryCursor(3, for: devA)
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            let link = links.last!
            let epochNow = UInt32(t0.timeIntervalSince1970)
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 3600, bootFirstSeq: 1, latestSeq: 3))
            manager.handleNotification(historyHeader(status: 0, count: 0, firstSeq: 0, latestSeq: 3,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 3600))

            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(link.disconnectCount, 1)
            XCTAssertEqual(link.abortCount, 0)
            XCTAssertEqual(manager.state(for: devA).phase, .idle)
            XCTAssertEqual(manager.state(for: devA).lastAddedCount, 0)
        }
    }

    func testCursorAheadStatus3ResetsCursorAndRetriesOnce() {
        withHarness { store, manager, defaults, links, _ in
            store.setHistoryCursor(500, for: devA)
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            let link = links.last!
            let epochNow = UInt32(t0.timeIntervalSince1970)

            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 60, bootFirstSeq: 1, latestSeq: 2))
            // Initial request uses cursor + 1 = 501
            XCTAssertEqual(Array(link.writes[1].data), [0x11, 0xF5, 0x01, 0x00, 0x00, 0xF0, 0x03])

            // Device responds status = 3 (Flash erased, local cursor ahead)
            manager.handleNotification(historyHeader(status: 3, count: 0, firstSeq: 0, latestSeq: 2,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 60))
            XCTAssertEqual(store.historyCursor(for: devA), 0)
            XCTAssertEqual(defaults.integer(forKey: "history_sync_seq_\(devA.uuidString)"), 0)
            XCTAssertTrue(manager.inProgress)
            // Retried with since_seq = 0
            XCTAssertEqual(link.writes.count, 3)
            XCTAssertEqual(Array(link.writes[2].data), [0x11, 0, 0, 0, 0, 0xF0, 0x03])

            // Retry succeeds
            manager.handleNotification(historyHeader(status: 0, count: 1, firstSeq: 1, latestSeq: 2,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 60))
            manager.handleNotification(dataPacket(packetSeq: 0, records: [makeRecord(seq: 1, timestamp: epochNow - 30, co2: 650)]))
            manager.handleNotification(endPacket(status: 0, lastSeq: 1))
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(store.historyCursor(for: devA), 1)
            XCTAssertEqual(manager.state(for: devA).phase, .idle)
        }
    }

    func testCursorAheadStatus3TwiceFails() {
        withHarness { store, manager, _, links, _ in
            store.setHistoryCursor(500, for: devA)
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            let link = links.last!
            let epochNow = UInt32(t0.timeIntervalSince1970)
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 60, bootFirstSeq: 1, latestSeq: 2))
            manager.handleNotification(historyHeader(status: 3, count: 0, firstSeq: 0, latestSeq: 2,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 60))
            manager.handleNotification(historyHeader(status: 3, count: 0, firstSeq: 0, latestSeq: 2,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 60))
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(manager.state(for: devA).phase, .failed)
            XCTAssertEqual(link.abortCount, 1)
            XCTAssertEqual(link.disconnectCount, 1)
        }
    }

    func testErrorStatusAndBadPacketAbortSync() {
        withHarness { store, manager, _, links, clock in
            let epochNow = UInt32(t0.timeIntervalSince1970)

            // Non-zero TIME_SYNC status
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            var link = links.last!
            manager.handleNotification(timeSyncResponse(status: 2, epochNow: epochNow, uptimeNow: 60, bootFirstSeq: 1, latestSeq: 2))
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(manager.state(for: devA).phase, .failed)
            XCTAssertEqual(link.abortCount, 1)

            // Out-of-order packet_seq
            clock.now = t0.addingTimeInterval(10)
            store.ingest(advPacket(co2: 801, seq: 2, historyReady: true), deviceID: devA, at: clock.now)
            manager.syncNow(for: devA, at: clock.now)
            link = links.last!
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 60, bootFirstSeq: 1, latestSeq: 2))
            manager.handleNotification(historyHeader(status: 0, count: 2, firstSeq: 1, latestSeq: 2,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 60))
            manager.handleNotification(dataPacket(packetSeq: 1, records: [makeRecord(seq: 1, timestamp: epochNow - 60)]))
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(manager.state(for: devA).phase, .failed)
            XCTAssertEqual(link.abortCount, 1)
            XCTAssertEqual(store.historyCursor(for: devA), 0)

            // Bad CRC record inside Data packet
            clock.now = t0.addingTimeInterval(20)
            store.ingest(advPacket(co2: 802, seq: 3, historyReady: true), deviceID: devA, at: clock.now)
            manager.syncNow(for: devA, at: clock.now)
            link = links.last!
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 60, bootFirstSeq: 1, latestSeq: 2))
            manager.handleNotification(historyHeader(status: 0, count: 1, firstSeq: 1, latestSeq: 2,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 60))
            var corrupted = dataPacket(packetSeq: 0, records: [makeRecord(seq: 1, timestamp: epochNow - 60)])
            corrupted[10] ^= 0xFF
            manager.handleNotification(corrupted)
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(manager.state(for: devA).phase, .failed)
            XCTAssertEqual(link.abortCount, 1)
            XCTAssertEqual(store.historyCursor(for: devA), 0)
        }
    }

    func testBusyMutexWithCalibrationOTAAndSelectionLock() {
        withHarness { store, manager, _, links, clock in
            let ota = OTAManager()
            store.otaManager = ota

            // Calibrating blocks auto-sync from connecting
            store.calibrating = true
            store.ingest(advPacket(co2: 600, seq: 1, historyReady: true), deviceID: devA, at: t0)
            XCTAssertTrue(links.createdIDs.isEmpty)
            XCTAssertFalse(manager.inProgress)

            // Once calibration finishes, selection refreshes and queued sync starts
            store.calibrating = false
            clock.now = t0.addingTimeInterval(1)
            store.refreshSelection(at: clock.now)
            XCTAssertEqual(store.selectedDeviceID, devA)
            manager.evaluateAutoSync(at: clock.now)
            XCTAssertEqual(links.createdIDs, [devA])
            XCTAssertTrue(manager.inProgress)
            XCTAssertTrue(store.isSelectionLocked)

            // While syncing, calibration / unbind / bind / device selection are blocked
            clock.now = t0.addingTimeInterval(2)
            store.ingest(advPacket(co2: 610, seq: 1, historyReady: true), deviceID: devB, at: clock.now)
            store.selectDevice(devB, at: clock.now)
            XCTAssertEqual(store.selectedDeviceID, devA)
            store.calibrateCO2(for: devA)
            XCTAssertFalse(store.calibrating)
            store.unbindMijia(for: devA)
            XCTAssertFalse(store.calibrating)
            store.enterBindMode()
            XCTAssertFalse(store.calibrating)

            // Finish devA sync -> devB was queued while busy and now starts
            clock.now = t0.addingTimeInterval(3)
            completeEmptySync(manager: manager, link: links.last!, at: clock.now)
            XCTAssertTrue(manager.inProgress)
            XCTAssertEqual(manager.activeDeviceID, devB)
            clock.now = t0.addingTimeInterval(4)
            completeEmptySync(manager: manager, link: links.last!, at: clock.now)

            // OTA inProgress blocks both manual sync and periodic auto-sync
            ota.inProgress = true
            clock.now = t0.addingTimeInterval(605)
            store.ingest(advPacket(co2: 605, seq: 2, historyReady: true), deviceID: devA, at: clock.now)
            XCTAssertFalse(manager.inProgress)
            XCTAssertFalse(manager.canManualSync(for: devA, at: clock.now))
            manager.syncNow(for: devA, at: clock.now)
            XCTAssertFalse(manager.inProgress)

            // Once OTA finishes, pending periodic auto-sync starts
            ota.inProgress = false
            clock.now = t0.addingTimeInterval(606)
            store.ingest(advPacket(co2: 606, seq: 3, historyReady: true), deviceID: devA, at: clock.now)
            manager.evaluateAutoSync(at: clock.now)
            XCTAssertTrue(manager.inProgress)
            XCTAssertEqual(manager.activeDeviceID, devA)
        }
    }

    func testFailureCooldownBlocksAutoRetryFor60Seconds() {
        withHarness { store, manager, _, links, clock in
            store.ingest(advPacket(co2: 600, seq: 1, historyReady: true), deviceID: devA, at: t0)
            XCTAssertEqual(links.createdIDs.count, 1)

            // Fail via timeout at t0
            manager.handleTimeout(at: t0)
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(manager.state(for: devA).phase, .failed)
            XCTAssertNotNil(manager.state(for: devA).errorMessage)
            XCTAssertEqual(links.last!.abortCount, 1)

            // Keep device continuously online during 60s cooldown -> must NOT auto-retry
            var seq: UInt16 = 2
            for offset in [10.0, 20.0, 30.0, 40.0, 50.0, 59.0] {
                clock.now = t0.addingTimeInterval(offset)
                store.ingest(advPacket(co2: 601, seq: seq, historyReady: true), deviceID: devA, at: clock.now)
                manager.evaluateAutoSync(at: clock.now)
                seq &+= 1
            }
            clock.now = t0.addingTimeInterval(59.9)
            manager.evaluateAutoSync(at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 1)

            // At 60s cooldown expires -> auto-retry
            clock.now = t0.addingTimeInterval(60)
            manager.evaluateAutoSync(at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 2)
            XCTAssertTrue(manager.inProgress)
        }
    }

    func testMultiDeviceQueueSyncsSequentially() {
        withHarness { store, manager, _, links, _ in
            // Simulate both devices discovered while calibrating so both enqueue before pumping
            store.calibrating = true
            store.ingest(advPacket(co2: 600, seq: 1, historyReady: true), deviceID: devA, at: t0)
            store.ingest(advPacket(co2: 610, seq: 1, historyReady: true), deviceID: devB, at: t0)
            XCTAssertTrue(links.createdIDs.isEmpty)

            store.calibrating = false
            manager.evaluateAutoSync(at: t0.addingTimeInterval(1))
            XCTAssertEqual(links.createdIDs, [devA])
            XCTAssertEqual(manager.activeDeviceID, devA)
            XCTAssertEqual(manager.state(for: devB).phase, .queued)

            // Finishing devA immediately starts devB
            completeEmptySync(manager: manager, link: links.last!, at: t0.addingTimeInterval(2))
            XCTAssertEqual(links.createdIDs, [devA, devB])
            XCTAssertEqual(manager.activeDeviceID, devB)
            XCTAssertTrue(manager.inProgress)

            completeEmptySync(manager: manager, link: links.last!, at: t0.addingTimeInterval(3))
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(manager.state(for: devA).phase, .idle)
            XCTAssertEqual(manager.state(for: devB).phase, .idle)
        }
    }

    func testWindowedAckAndIncrementalBatchCursorPersistence() {
        withHarness { store, manager, defaults, links, _ in
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            let link = links.last!
            let epochNow = UInt32(t0.timeIntervalSince1970)
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 5000, bootFirstSeq: 1, latestSeq: 5))
            manager.handleNotification(historyHeader(status: 0, count: 5, firstSeq: 1, latestSeq: 5,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 5000))

            // Send 4 packets -> merge/persist once per window right before ACK (not per packet)
            var seq: UInt32 = 1
            for pktIdx: UInt16 in 0..<4 {
                manager.handleNotification(dataPacket(packetSeq: pktIdx, records: [
                    makeRecord(seq: seq, timestamp: epochNow - UInt32(5 - Int(seq)) * 600, co2: UInt16(600 + seq))
                ]))
                if pktIdx < 3 {
                    XCTAssertEqual(store.historyCursor(for: devA), 0, "Unacknowledged window must not be persisted per packet")
                    XCTAssertNil(defaults.object(forKey: "history_sync_seq_\(devA.uuidString)"))
                } else {
                    XCTAssertEqual(store.historyCursor(for: devA), 4, "Window must be merged and persisted before ACK")
                }
                seq += 1
            }
            XCTAssertEqual(store.devices[devA]?.history.count, 5) // 1 live + 4 history merged in one batch
            let ackWrites = link.writes.filter { $0.data.first == 0x13 }
            XCTAssertFalse(ackWrites.isEmpty)
            XCTAssertEqual(ackWrites.last?.data, Data([0x13, 0x04, 0x00]))
            XCTAssertEqual(ackWrites.last?.withResponse, false)

            // 5th packet + END
            manager.handleNotification(dataPacket(packetSeq: 4, records: [
                makeRecord(seq: 5, timestamp: epochNow - 60, co2: 650)
            ]))
            XCTAssertEqual(store.historyCursor(for: devA), 5)
            manager.handleNotification(endPacket(status: 0, lastSeq: 5))
            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(manager.state(for: devA).lastAddedCount, 5)
        }
    }

    func testManualSyncAvailability() {
        withHarness { store, manager, _, links, clock in
            // Unsupported offline device -> cannot sync
            store.ingest(advPacket(co2: 590, seq: 1, historyReady: false), deviceID: devA, at: t0.addingTimeInterval(-60))
            XCTAssertFalse(manager.canManualSync(for: devA, at: t0))

            // Online supported device -> auto sync starts, then fail to enter cooldown
            store.ingest(advPacket(co2: 600, seq: 2, historyReady: true), deviceID: devA, at: t0)
            manager.handleTimeout(at: t0)
            XCTAssertFalse(manager.inProgress)

            // Manual sync is allowed online & not busy, even during cooldown
            clock.now = t0.addingTimeInterval(10)
            store.ingest(advPacket(co2: 601, seq: 3, historyReady: true), deviceID: devA, at: clock.now)
            XCTAssertTrue(manager.canManualSync(for: devA, at: clock.now))
            manager.syncNow(for: devA, at: clock.now)
            XCTAssertTrue(manager.inProgress)
            XCTAssertEqual(links.createdIDs.count, 2)

            // While syncing -> busy -> manual sync disabled for all devices
            XCTAssertFalse(manager.canManualSync(for: devA, at: clock.now))
            XCTAssertFalse(manager.canManualSync(for: devB, at: clock.now))

            // Supported device that has gone offline (>15s) -> manual sync disabled
            completeEmptySync(manager: manager, link: links.last!, at: clock.now)
            clock.now = t0.addingTimeInterval(40)
            XCTAssertFalse(manager.canManualSync(for: devA, at: clock.now))
        }
    }

    func testLargeGapJumpsStraightToNewestSevenDayWindow() {
        withHarness { store, manager, _, links, _ in
            store.setHistoryCursor(5, for: devA)
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            let link = links.last!
            let epochNow = UInt32(t0.timeIntervalSince1970)
            // 2000 - 5 > 1008：更旧的记录必然超出 7 天保留期，直接请求最新 1008 条（since_seq = 0）
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 9000, bootFirstSeq: 1, latestSeq: 2000))
            XCTAssertEqual(Array(link.writes[1].data), [0x11, 0, 0, 0, 0, 0xF0, 0x03])
        }
    }

    func testEndWithMoreRecordsContinuesNextBatchInSameConnection() {
        withHarness { store, manager, _, links, _ in
            store.ingest(advPacket(co2: 800, seq: 1, historyReady: true), deviceID: devA, at: t0)
            let link = links.last!
            let epochNow = UInt32(t0.timeIntervalSince1970)
            manager.handleNotification(timeSyncResponse(epochNow: epochNow, uptimeNow: 500, bootFirstSeq: 1, latestSeq: 1010))
            // 满批（count == 1008）且 END 时 lastSeq < latestSeq，说明本批被上限截断，需同连接续拉
            manager.handleNotification(historyHeader(status: 0, count: 1008, firstSeq: 1, latestSeq: 1010,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 500))
            for pkt: UInt16 in 0..<4 {
                let s = UInt32(pkt) + 1
                manager.handleNotification(dataPacket(packetSeq: pkt, records: [
                    makeRecord(seq: s, timestamp: epochNow - UInt32(10 - s) * 600)
                ]))
            }
            XCTAssertEqual(link.writes.last?.data, Data([0x13, 0x04, 0x00]))
            manager.handleNotification(endPacket(status: 0, lastSeq: 4))

            XCTAssertTrue(manager.inProgress)
            XCTAssertEqual(link.disconnectCount, 0)
            XCTAssertEqual(Array(link.writes.last!.data), [0x11, 5, 0, 0, 0, 0xF0, 0x03])

            manager.handleNotification(historyHeader(status: 0, count: 2, firstSeq: 1009, latestSeq: 1010,
                                                     bootFirstSeq: 1, epochNow: epochNow, uptimeNow: 500))
            manager.handleNotification(dataPacket(packetSeq: 0, records: [
                makeRecord(seq: 1009, timestamp: epochNow - 1200),
                makeRecord(seq: 1010, timestamp: epochNow - 600)
            ]))
            manager.handleNotification(endPacket(status: 0, lastSeq: 1010))

            XCTAssertFalse(manager.inProgress)
            XCTAssertEqual(link.disconnectCount, 1)
            XCTAssertEqual(store.historyCursor(for: devA), 1010)
            XCTAssertEqual(manager.state(for: devA).lastAddedCount, 6)
        }
    }

    func testOfflineFlapWithin60SecondsAfterSuccessDoesNotReconnect() {
        withHarness { store, manager, _, links, clock in
            store.ingest(advPacket(co2: 600, seq: 1, historyReady: true), deviceID: devA, at: t0)
            completeEmptySync(manager: manager, link: links.last!, at: t0)
            XCTAssertEqual(links.createdIDs.count, 1)

            // 50s 时观测到离线，59s 恢复：距上次成功 < 60s，不因抖动重连
            manager.evaluateAutoSync(at: t0.addingTimeInterval(50))
            clock.now = t0.addingTimeInterval(59)
            store.ingest(advPacket(co2: 601, seq: 2, historyReady: true), deviceID: devA, at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 1)

            // 再次离线并在 60s 防抖窗口之后恢复：正常触发补同步
            manager.evaluateAutoSync(at: t0.addingTimeInterval(80))
            clock.now = t0.addingTimeInterval(85)
            store.ingest(advPacket(co2: 602, seq: 3, historyReady: true), deviceID: devA, at: clock.now)
            XCTAssertEqual(links.createdIDs.count, 2)
        }
    }

    func testStartSyncFailureResetsQueuedPhaseToIdle() {
        withHarness { store, manager, _, links, _ in
            manager.linkProvider = { _ in nil } // 模拟蓝牙暂不可用，bleTarget 返回 nil
            store.ingest(advPacket(co2: 600, seq: 1, historyReady: true), deviceID: devA, at: t0)
            XCTAssertFalse(manager.inProgress)
            XCTAssertTrue(links.createdIDs.isEmpty)
            XCTAssertEqual(manager.state(for: devA).phase, .idle)
        }
    }

    // MARK: - Harness

    @MainActor
    private final class TestClock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    @MainActor
    private final class LinkFactory {
        var createdIDs: [UUID] = []
        var links: [MockHistorySyncLink] = []
        var last: MockHistorySyncLink? { links.last }

        func make(for id: UUID) -> HistorySyncLink {
            let link = MockHistorySyncLink()
            createdIDs.append(id)
            links.append(link)
            return link
        }
    }

    private func withHarness(_ body: (SensorStore, HistorySyncManager, UserDefaults, LinkFactory, TestClock) -> Void) {
        let suite = "com.daikin.airtray.sync-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SensorStore(defaults: defaults, startsServices: false)
        let manager = HistorySyncManager()
        let factory = LinkFactory()
        let clock = TestClock(t0)
        manager.linkProvider = { id in factory.make(for: id) }
        manager.nowProvider = { clock.now }
        manager.attach(store: store)
        body(store, manager, defaults, factory, clock)
    }

    private func completeEmptySync(manager: HistorySyncManager, link: MockHistorySyncLink, at date: Date) {
        let epoch = UInt32(date.timeIntervalSince1970)
        manager.handleNotification(timeSyncResponse(epochNow: epoch, uptimeNow: 100, bootFirstSeq: 1, latestSeq: 0))
        manager.handleNotification(historyHeader(status: 0, count: 0, firstSeq: 0, latestSeq: 0,
                                                 bootFirstSeq: 1, epochNow: epoch, uptimeNow: 100))
    }

    private func advPacket(co2: UInt16, seq: UInt16, historyReady: Bool) -> Data {
        let state: UInt8 = 0x0D | (historyReady ? 0x20 : 0x00)
        return Data([
            0xD1, 0x01,
            0xEB, 0x00,
            0xF4, 0x01,
            UInt8(co2 & 0xFF), UInt8(co2 >> 8),
            12, 0,
            18, 0,
            0xFF, 0xFF,
            90,
            0x07,
            state,
            UInt8(seq & 0xFF), UInt8(seq >> 8),
            1, 1, historyReady ? 8 : 7
        ])
    }

    private func makeRecord(seq: UInt32, timestamp: UInt32, co2: UInt16 = 600) -> HistoryRecord {
        HistoryRecord(flags: 0x0F, health: 0x07, seq: seq, timestamp: timestamp,
                      tempX10: 230, humX10: 500, co2: co2, pm25Raw: 10, pm10Raw: 15)
    }

    private func timeSyncResponse(status: UInt8 = 0, epochNow: UInt32, uptimeNow: UInt32,
                                  bootFirstSeq: UInt32, latestSeq: UInt32) -> Data {
        var b: [UInt8] = [0x10, status]
        b += le32(epochNow) + le32(uptimeNow) + le32(bootFirstSeq) + le32(latestSeq)
        return Data(b)
    }

    private func historyHeader(status: UInt8, count: UInt16, firstSeq: UInt32, latestSeq: UInt32,
                               bootFirstSeq: UInt32, epochNow: UInt32, uptimeNow: UInt32) -> Data {
        var b: [UInt8] = [0x11, status]
        b += [UInt8(count & 0xFF), UInt8(count >> 8)]
        b += le32(firstSeq) + le32(latestSeq) + le32(bootFirstSeq) + le32(epochNow) + le32(uptimeNow)
        return Data(b)
    }

    private func dataPacket(packetSeq: UInt16, records: [HistoryRecord]) -> Data {
        var d = Data([0x12, UInt8(packetSeq & 0xFF), UInt8(packetSeq >> 8), UInt8(records.count)])
        for r in records { d.append(r.encode()) }
        return d
    }

    private func endPacket(status: UInt8, lastSeq: UInt32) -> Data {
        Data([0x14, status] + le32(lastSeq))
    }

    private func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
    }
}
